//
//  PDFImageLayerStore.swift
//  ExtractInteract
//
//  True PDF Image-Layer state manager and live CGPDFPage renderer.
//  Keeps figure moves, resizes, pastes, deletions, and Undo/Redo completely out of
//  PDFPage.annotations (so Notes stay clean and zero white-out masks are ever created).
//

import AppKit
import CoreGraphics
import Foundation
import PDFKit
import os

extension Notification.Name {
    /// Posted whenever the live Image Layer on a page changes (move, resize, insert, delete, undo/redo).
    /// `object` is the owning `PDFDocument`; `userInfo` contains `pageIndex: Int` and `didMutateDocument: Bool`.
    public static let PDFImageLayerDidChange = Notification.Name("ExtractInteract_PDFImageLayerDidChange")
}

private nonisolated let imageLayerLog = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFImageLayerStore")

// MARK: - Thread-Safe Live Page Registry & NativePDFPage Subclass

/// Lock-protected lookup mapping each edited `PDFPage` instance to its live patched `CGPDFPage`.
/// Accessed from both `@MainActor` (updates) and PDFKit's background tile rendering thread (`NativePDFPage.draw`).
nonisolated final class PDFImageLayerLivePageRegistry: @unchecked Sendable {
    static let shared = PDFImageLayerLivePageRegistry()

    private final class Entry: NSObject {
        weak var page: PDFPage?
        let cgDoc: CGPDFDocument // Retain parent CGPDFDocument so `cgPage` stays valid while referenced
        let cgPage: CGPDFPage
        let revision: Int
        let renderToken: Int

        init(page: PDFPage, cgDoc: CGPDFDocument, cgPage: CGPDFPage, revision: Int, renderToken: Int) {
            self.page = page
            self.cgDoc = cgDoc
            self.cgPage = cgPage
            self.revision = revision
            self.renderToken = renderToken
        }
    }

    private struct RenderedRegion {
        let pageRect: CGRect
        let token: Int
    }

    private final class RegionLog: NSObject {
        var entries: [RenderedRegion] = []
    }

    private let lock = NSLock()
    private var entries = NSMapTable<PDFPage, Entry>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )
    private var currentTokens = NSMapTable<PDFPage, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )
    private var renderedTokens = NSMapTable<PDFPage, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )
    private var renderedRegions = NSMapTable<PDFPage, RegionLog>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )
    private var nextToken: Int = 1

    private init() {}

    struct LivePageSnapshot: @unchecked Sendable {
        let cgDoc: CGPDFDocument?
        let cgPage: CGPDFPage?
        let revision: Int
        let renderToken: Int
    }

    func snapshot(for page: PDFPage) -> LivePageSnapshot {
        lock.lock()
        let found = entries.object(forKey: page)
        let token = currentTokens.object(forKey: page)?.intValue ?? 0
        lock.unlock()
        if let found, found.page === page {
            return LivePageSnapshot(cgDoc: found.cgDoc, cgPage: found.cgPage, revision: found.revision, renderToken: token)
        }
        return LivePageSnapshot(cgDoc: nil, cgPage: nil, revision: 0, renderToken: token)
    }

    func restoreSnapshot(_ snapshot: LivePageSnapshot, for page: PDFPage) {
        if let cgDoc = snapshot.cgDoc, let cgPage = snapshot.cgPage {
            setLivePage(cgDoc: cgDoc, cgPage: cgPage, for: page, revision: snapshot.revision)
        } else {
            clearLivePage(for: page)
        }
    }

    func setLivePage(cgDoc: CGPDFDocument, cgPage: CGPDFPage, for page: PDFPage, revision: Int) {
        lock.lock()
        let token = nextToken
        nextToken += 1
        let entry = Entry(page: page, cgDoc: cgDoc, cgPage: cgPage, revision: revision, renderToken: token)
        entries.setObject(entry, forKey: page)
        currentTokens.setObject(NSNumber(value: token), forKey: page)
        lock.unlock()
    }

    func clearLivePage(for page: PDFPage) {
        lock.lock()
        entries.removeObject(forKey: page)
        let token = nextToken
        nextToken += 1
        currentTokens.setObject(NSNumber(value: token), forKey: page)
        lock.unlock()
    }

    func clearPages(belongingTo document: PDFDocument) {
        lock.lock()
        var pagesToRemove: [PDFPage] = []
        for enumerator in [
            entries.keyEnumerator(),
            currentTokens.keyEnumerator(),
            renderedTokens.keyEnumerator(),
            renderedRegions.keyEnumerator()
        ] {
            while let page = enumerator.nextObject() as? PDFPage {
                if page.document === document {
                    pagesToRemove.append(page)
                }
            }
        }
        for page in pagesToRemove {
            entries.removeObject(forKey: page)
            currentTokens.removeObject(forKey: page)
            renderedTokens.removeObject(forKey: page)
            renderedRegions.removeObject(forKey: page)
        }
        lock.unlock()
    }

    /// Rebuilds the weak-keyed map tables retaining only live `PDFPage` keys so deallocated
    /// pages' `Entry` objects (and their `CGPDFDocument` / mapped data) release immediately even
    /// when Objective-C zeroes weak document refs before associated-object `deinit`.
    func purgeDeallocatedPages() {
        lock.lock()
        defer { lock.unlock() }

        // A revert drops the override but still has a generation and may be awaiting
        // replacement tiles. The four tables intentionally have different live keys.
        func liveEntries<Value: AnyObject>(_ source: NSMapTable<PDFPage, Value>) -> NSMapTable<PDFPage, Value> {
            let result = NSMapTable<PDFPage, Value>(
                keyOptions: [.weakMemory, .objectPointerPersonality],
                valueOptions: [.strongMemory]
            )
            let keys = source.keyEnumerator()
            while let page = keys.nextObject() as? PDFPage {
                if let value = source.object(forKey: page) {
                    result.setObject(value, forKey: page)
                }
            }
            return result
        }
        entries = liveEntries(entries)
        currentTokens = liveEntries(currentTokens)
        renderedTokens = liveEntries(renderedTokens)
        renderedRegions = liveEntries(renderedRegions)
    }

    func entry(for page: PDFPage) -> (cgPage: CGPDFPage, revision: Int)? {
        lock.lock()
        let found = entries.object(forKey: page)
        lock.unlock()
        guard let found, found.page === page else { return nil }
        return (found.cgPage, found.revision)
    }

    func drawSnapshot(for page: PDFPage) -> (cgPage: CGPDFPage?, token: Int) {
        lock.lock()
        let found = entries.object(forKey: page)
        let token = currentTokens.object(forKey: page)?.intValue ?? 0
        lock.unlock()
        if let found, found.page === page {
            return (found.cgPage, found.renderToken)
        }
        return (nil, token)
    }

    func markRendered(token: Int, pageRect: CGRect? = nil, for page: PDFPage) {
        lock.lock()
        let prev = renderedTokens.object(forKey: page)?.intValue ?? 0
        if token > prev {
            renderedTokens.setObject(NSNumber(value: token), forKey: page)
        }
        if let pageRect, !pageRect.isNull, !pageRect.isEmpty {
            let log: RegionLog
            if let existing = renderedRegions.object(forKey: page) {
                log = existing
            } else {
                let created = RegionLog()
                renderedRegions.setObject(created, forKey: page)
                log = created
            }
            log.entries.append(RenderedRegion(pageRect: pageRect, token: token))
            if log.entries.count > 32 {
                log.entries.removeFirst(log.entries.count - 32)
            }
        }
        lock.unlock()
    }

    func hasRenderedRegion(covering dirtyPageRect: CGRect, atLeastToken targetToken: Int, for page: PDFPage) -> Bool {
        guard !dirtyPageRect.isNull, !dirtyPageRect.isEmpty else {
            return lastRenderedToken(for: page) >= targetToken
        }
        let samples = Self.samplePoints(in: dirtyPageRect)
        lock.lock()
        let log = renderedRegions.object(forKey: page)
        let entriesSnapshot = log?.entries ?? []
        lock.unlock()
        guard !entriesSnapshot.isEmpty else { return false }

        for pt in samples {
            guard let latest = entriesSnapshot.last(where: { $0.pageRect.insetBy(dx: -1.5, dy: -1.5).contains(pt) }),
                  latest.token >= targetToken else {
                return false
            }
        }
        return true
    }

    func hasStaleDraw(below targetToken: Int, intersecting dirtyPageRect: CGRect, for page: PDFPage) -> Bool {
        guard !dirtyPageRect.isNull, !dirtyPageRect.isEmpty else { return false }
        let samples = Self.samplePoints(in: dirtyPageRect)
        lock.lock()
        let entriesSnapshot = renderedRegions.object(forKey: page)?.entries ?? []
        lock.unlock()
        guard !entriesSnapshot.isEmpty else { return false }

        for pt in samples {
            if let latest = entriesSnapshot.last(where: { $0.pageRect.insetBy(dx: -1.5, dy: -1.5).contains(pt) }),
               latest.token < targetToken {
                return true
            }
        }
        return false
    }

    private static func samplePoints(in rect: CGRect) -> [CGPoint] {
        let minX = rect.minX + min(1.0, rect.width * 0.1)
        let maxX = rect.maxX - min(1.0, rect.width * 0.1)
        let minY = rect.minY + min(1.0, rect.height * 0.1)
        let maxY = rect.maxY - min(1.0, rect.height * 0.1)
        let fractions: [CGFloat] = [0.0, 0.33, 0.67, 1.0]
        var pts: [CGPoint] = []
        pts.reserveCapacity(16)
        for fx in fractions {
            let x = minX + (maxX - minX) * fx
            for fy in fractions {
                let y = minY + (maxY - minY) * fy
                pts.append(CGPoint(x: x, y: y))
            }
        }
        return pts
    }

    func currentRenderToken(for page: PDFPage) -> Int {
        lock.lock()
        let token = currentTokens.object(forKey: page)?.intValue ?? 0
        lock.unlock()
        return token
    }

    func lastRenderedToken(for page: PDFPage) -> Int {
        lock.lock()
        let token = renderedTokens.object(forKey: page)?.intValue ?? 0
        lock.unlock()
        return token
    }
}

/// Custom `PDFPage` subclass instantiated by `PDFDocumentDelegate.classForPage()`.
/// Intentionally defines NO non-zero stored Swift properties because PDFKit instantiates
/// pages via CoreGraphics paths that can skip Swift property initializers.
public final class NativePDFPage: PDFPage {
    /// Returns the live patched `CGPDFPage` if this page has Image Layer edits, or `page.pageRef` otherwise.
    public nonisolated static func effectivePageRef(for page: PDFPage) -> CGPDFPage? {
        PDFImageLayerLivePageRegistry.shared.entry(for: page)?.cgPage ?? page.pageRef
    }

    /// Monotonic per-page Image Layer revision (0 when unedited) used for cache invalidation.
    public nonisolated static func liveRevision(for page: PDFPage) -> Int {
        PDFImageLayerLivePageRegistry.shared.entry(for: page)?.revision ?? 0
    }

    /// Strictly monotonic per-page render token across edits, drag-hide transitions, and baseline reverts.
    public nonisolated static func currentRenderToken(for page: PDFPage) -> Int {
        PDFImageLayerLivePageRegistry.shared.currentRenderToken(for: page)
    }

    /// Highest render token drawn by `NativePDFPage.draw(with:to:)` for `page`.
    public nonisolated static func lastRenderedToken(for page: PDFPage) -> Int {
        PDFImageLayerLivePageRegistry.shared.lastRenderedToken(for: page)
    }

    /// Returns `true` only when every quadrant/sample point in `dirtyPageRect` was most recently
    /// drawn for screen display with `token >= targetToken`.
    nonisolated static func hasRenderedRegion(covering dirtyPageRect: CGRect, atLeastToken targetToken: Int, for page: PDFPage) -> Bool {
        PDFImageLayerLivePageRegistry.shared.hasRenderedRegion(covering: dirtyPageRect, atLeastToken: targetToken, for: page)
    }

    /// Returns `true` if any sample point in `dirtyPageRect` was most recently drawn with a stale token `< targetToken`.
    nonisolated static func hasStaleDraw(below targetToken: Int, intersecting dirtyPageRect: CGRect, for page: PDFPage) -> Bool {
        PDFImageLayerLivePageRegistry.shared.hasStaleDraw(below: targetToken, intersecting: dirtyPageRect, for: page)
    }

    private nonisolated func screenDrawnPageRect(for box: PDFDisplayBox, in context: CGContext) -> CGRect? {
        guard !NativeFreeTextAnnotation.isOffscreenRenderingOnCurrentThread else { return nil }
        let pageBounds = self.bounds(for: box)
        guard !pageBounds.isNull, !pageBounds.isEmpty else { return nil }
        let toDisplay = self.transform(for: box)
        let displayBounds = pageBounds.applying(toDisplay).standardized
        let rawClip = context.boundingBoxOfClipPath
        if rawClip.isNull || rawClip.isInfinite {
            return pageBounds
        }
        let clippedDisplay = rawClip.intersection(displayBounds)
        guard !clippedDisplay.isNull, !clippedDisplay.isEmpty,
              clippedDisplay.width > 0.5, clippedDisplay.height > 0.5 else {
            return nil
        }
        let inv = toDisplay.inverted()
        let mapped = clippedDisplay.applying(inv).standardized.intersection(pageBounds)
        return (!mapped.isNull && !mapped.isEmpty) ? mapped : nil
    }

    public nonisolated override func draw(with box: PDFDisplayBox, to context: CGContext) {
        let drawnPageRect = screenDrawnPageRect(for: box, in: context)
        let snapshot = PDFImageLayerLivePageRegistry.shared.drawSnapshot(for: self)
        guard let liveRef = snapshot.cgPage else {
            super.draw(with: box, to: context)
            PDFImageLayerLivePageRegistry.shared.markRendered(token: snapshot.token, pageRect: drawnPageRect, for: self)
            return
        }

        context.saveGState()
        context.concatenate(self.transform(for: box))
        context.drawPDFPage(liveRef)

        // Screen `PDFPageLayerTile` draws annotations separately in `effectsLayer`;
        // offscreen consumers (Retina crop, Loupe, print, thumbnails) draw annotations explicitly here.
        if NativeFreeTextAnnotation.isOffscreenRenderingOnCurrentThread {
            for ann in self.annotations where ann.shouldDisplay {
                ann.draw(with: box, in: context)
            }
        }
        context.restoreGState()
        PDFImageLayerLivePageRegistry.shared.markRendered(token: snapshot.token, pageRect: drawnPageRect, for: self)
    }

    public nonisolated override func thumbnail(of size: NSSize, for box: PDFDisplayBox) -> NSImage {
        guard PDFImageLayerLivePageRegistry.shared.entry(for: self) != nil else {
            return super.thumbnail(of: size, for: box)
        }
        let targetW = max(4, Int(size.width.rounded()))
        let targetH = max(4, Int(size.height.rounded()))
        let boxRect = self.bounds(for: box).applying(self.transform(for: box)).standardized
        guard boxRect.width > 0, boxRect.height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: targetW * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return super.thumbnail(of: size, for: box)
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        let scale = min(CGFloat(targetW) / boxRect.width, CGFloat(targetH) / boxRect.height)
        ctx.translateBy(
            x: (CGFloat(targetW) - boxRect.width * scale) * 0.5,
            y: (CGFloat(targetH) - boxRect.height * scale) * 0.5
        )
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -boxRect.origin.x, y: -boxRect.origin.y)
        NativeFreeTextAnnotation.withOffscreenRendering {
            self.draw(with: box, to: ctx)
        }
        if let cgImg = ctx.makeImage() {
            return NSImage(cgImage: cgImg, size: size)
        }
        return super.thumbnail(of: size, for: box)
    }
}

/// Delegate installed on `PDFDocument` before accessing pages so PDFKit creates `NativePDFPage` objects.
public final class NativePDFDocumentDelegate: NSObject, PDFDocumentDelegate {
    public func classForPage() -> AnyClass {
        NativePDFPage.self
    }
}

// MARK: - Zero-Copy Virtual Incremental CGDataProvider

/// Combines a memory-mapped base PDF buffer and a tiny incremental patch tail without copying
/// multi-hundred-megabyte documents on the heap.
private nonisolated final class VirtualIncrementalPDFDataReader {
    let base: Data
    let tail: Data
    let baseCount: Int
    var totalCount: Int { baseCount + tail.count }

    init(base: Data, tail: Data) {
        self.base = base
        self.tail = tail
        self.baseCount = base.count
    }

    func copyBytes(offset: off_t, count: Int, into dest: UnsafeMutableRawPointer) -> Int {
        let start = Int(offset)
        guard start >= 0 && start < totalCount && count > 0 else { return 0 }
        let available = min(count, totalCount - start)
        var written = 0
        if start < baseCount {
            let n1 = min(available, baseCount - start)
            base.withUnsafeBytes { src in
                if let ptr = src.baseAddress {
                    dest.copyMemory(from: ptr.advanced(by: start), byteCount: n1)
                }
            }
            written += n1
        }
        if written < available {
            let tailOffset = max(0, start - baseCount)
            let n2 = available - written
            tail.withUnsafeBytes { src in
                if let ptr = src.baseAddress {
                    dest.advanced(by: written).copyMemory(from: ptr.advanced(by: tailOffset), byteCount: n2)
                }
            }
            written += n2
        }
        return written
    }

    func makeCGPDFDocument() -> CGPDFDocument? {
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0,
            getBytePointer: nil,
            releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, pos, count in
                guard let info else { return 0 }
                let reader = Unmanaged<VirtualIncrementalPDFDataReader>.fromOpaque(info).takeUnretainedValue()
                return reader.copyBytes(offset: pos, count: count, into: buffer)
            },
            releaseInfo: { info in
                if let info {
                    Unmanaged<VirtualIncrementalPDFDataReader>.fromOpaque(info).release()
                }
            }
        )
        let retained = Unmanaged.passRetained(self).toOpaque()
        guard let provider = CGDataProvider(directInfo: retained, size: off_t(totalCount), callbacks: &callbacks) else {
            Unmanaged<VirtualIncrementalPDFDataReader>.fromOpaque(retained).release()
            return nil
        }
        return CGPDFDocument(provider)
    }
}

// MARK: - Image Layer Models & Store

/// Represents one figure tracked in the per-document Image Layer (moved/resized source, deleted source, or newly inserted image).
public struct ImageLayerItem: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let pageIndex: Int
    public let sourceHotspot: Hotspot?
    /// Untouched baseline PDF mediaBox rect for content-stream matching (equal to `rect` initially; `.zero` for pasted images).
    public let baselineRect: CGRect
    /// Current PDF mediaBox rect on the page.
    public var rect: CGRect
    public var cgImage: CGImage?
    public let isVectorSource: Bool
    public var isDeleted: Bool
    public let isInserted: Bool
    /// Sampled slide background color around the figure's original rect for non-white slide fallback masks.
    public let sampledBackgroundColor: NSColor
    /// True only while actively dragging/resizing so the source image hides cleanly behind the 120fps overlay sprite.
    public var hiddenDuringDrag: Bool = false
    /// Layer ordering relative to native page content.
    public var layerPlacement: PDFElementLayerPlacement
    /// Relative z-index among layered figures.
    public var zOrder: Int
    /// True when baseline artwork was replaced with a transparent/processed image.
    public var hasCustomImageReplacement: Bool

    public init(
        id: UUID,
        pageIndex: Int,
        sourceHotspot: Hotspot?,
        baselineRect: CGRect,
        rect: CGRect,
        cgImage: CGImage?,
        isVectorSource: Bool,
        isDeleted: Bool,
        isInserted: Bool,
        sampledBackgroundColor: NSColor = .white,
        hiddenDuringDrag: Bool = false,
        layerPlacement: PDFElementLayerPlacement = .auto,
        zOrder: Int = 0,
        hasCustomImageReplacement: Bool = false
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.sourceHotspot = sourceHotspot
        self.baselineRect = baselineRect
        self.rect = rect
        self.cgImage = cgImage
        self.isVectorSource = isVectorSource
        self.isDeleted = isDeleted
        self.isInserted = isInserted
        self.sampledBackgroundColor = sampledBackgroundColor
        self.hiddenDuringDrag = hiddenDuringDrag
        self.layerPlacement = layerPlacement
        self.zOrder = zOrder
        self.hasCustomImageReplacement = hasCustomImageReplacement
    }

    public var isModifiedFromBaseline: Bool {
        if isDeleted || isInserted || hiddenDuringDrag || hasCustomImageReplacement || layerPlacement != .auto || zOrder != 0 {
            return true
        }
        return abs(rect.minX - baselineRect.minX) > 0.15
            || abs(rect.minY - baselineRect.minY) > 0.15
            || abs(rect.width - baselineRect.width) > 0.15
            || abs(rect.height - baselineRect.height) > 0.15
    }

    func contains(_ point: CGPoint) -> Bool {
        if let sourceHotspot, !hasCustomImageReplacement {
            return sourceHotspot.contains(point, inFrame: rect)
        }
        return rect.contains(point)
    }

    public func hotspotRepresentation(on page: PDFPage, pageIndex: Int) -> Hotspot {
        let pageBounds = page.bounds(for: .mediaBox)
        let w = max(1.0, pageBounds.width)
        let h = max(1.0, pageBounds.height)
        var spot = Hotspot(
            id: sourceHotspot?.id ?? id,
            pageIndex: pageIndex,
            x: (rect.minX - pageBounds.minX) / w,
            y: 1.0 - ((rect.maxY - pageBounds.minY) / h),
            width: rect.width / w,
            height: rect.height / h,
            kind: .image,
            imageName: sourceHotspot?.imageName,
            sliceNames: sourceHotspot?.sliceNames,
            sliceRects: sourceHotspot?.sliceRects,
            pairedShadowNames: sourceHotspot?.pairedShadowNames,
            pairedShadowRects: sourceHotspot?.pairedShadowRects,
            drawIndex: sourceHotspot?.drawIndex,
            formPath: sourceHotspot?.formPath,
            isVectorGraphic: isVectorSource
        )
        if !hasCustomImageReplacement { spot.imageHitPaths = sourceHotspot?.imageHitPaths }
        return spot
    }
}

/// Represents one real content-stream PDF text edit tracked cleanly outside `PDFPage.annotations`.
/// Original PDF text glyphs at `baselineRect` are surgically removed from the PDF content stream
/// and replaced with transparent native PDF text runs (`PDFStyledTextRun`) — zero white-out masks.
nonisolated public struct TextLayerItem: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let pageIndex: Int
    /// Untouched baseline PDF mediaBox rect of the native text being replaced (`.zero` for brand-new text).
    public let baselineRect: CGRect
    /// Current PDF mediaBox rect of the edited text block.
    public var rect: CGRect
    /// Untouched baseline rich text at 1× PDF points (used to detect no-op cancel).
    public let originalAttributedText: NSAttributedString
    /// Current rich text at 1× PDF points (preserves mixed bold/italic/color runs across re-edits).
    public var attributedText: NSAttributedString
    /// Laid-out runs emitted directly into the PDF content stream.
    public var runs: [PDFStyledTextRun]
    public var isDeleted: Bool
    public var isCommitted: Bool
    /// True while `InlinePDFTextView` is actively editing this item so original/previous glyphs hide cleanly.
    public var hiddenDuringEdit: Bool
    /// Sampled background color ONLY used as last-resort fallback if 0 native text ops matched `baselineRect` (scanned raster PDFs).
    public let sampledBackgroundColor: NSColor

    /// When this item is a whole paragraph rather than a single line, the lines it was built from.
    ///
    /// This is what lets an edit to one line of a paragraph leave the others completely alone: on
    /// save, only the lines whose text actually changed are re-emitted, and a line that did not
    /// change is never matched, so its bytes are untouched. Empty for a single-line edit, which
    /// keeps the original behaviour exactly.
    public var blockLines: [BlockLine] = []

    /// True when the edited paragraph's left *and* right edges both lined up, which is what a
    /// justified paragraph looks like. A re-broken line then has to be re-spaced to reach the
    /// margin again, because the spacing the document stored was computed for the old breaks.
    public var blockIsJustified: Bool = false
    /// The width those justified lines reach.
    public var blockMeasure: CGFloat = 0
    /// Set once the text has been dragged away from where it was, so its new baseline is meant.
    public var wasMoved: Bool = false
    /// Cover & Retype: the original glyphs stay and are painted over in `sampledBackgroundColor`,
    /// with the new text drawn on top. Only set when the user chose it for a line the engine could
    /// not rewrite in the document's own font safely.
    public var coversOriginal: Bool = false
    /// The rect Cover & Retype paints over: the line's own extent, kept off any figure.
    public var coverRect: CGRect? = nil

    /// One line of an edited paragraph, as it was and as it now is.
    nonisolated public struct BlockLine: @unchecked Sendable {
        /// The line's own rect in the untouched document, used to match its text operators.
        public let originalRect: CGRect
        /// The line's text before editing, to compare against.
        public let originalText: String
        /// The line's text after editing. Equal to `originalText` when untouched.
        public var text: String
        /// The runs to emit for this line, when it changed.
        public var runs: [PDFStyledTextRun]
        /// Set when the paragraph no longer has this line at all, so its original text has to be
        /// cleared from the page rather than left behind.
        public var displacedByReflow: Bool = false
        /// Set when the whole paragraph was dragged to a new position, so even unchanged line text
        /// must strip its old operators and re-emit at the translated runs.
        public var movedFromOriginal: Bool = false
        /// Where the line's baseline sat in the untouched document, at its first glyph. The edited
        /// line is put back exactly there, whatever the editor's own font metrics would suggest.
        public var originalBaseline: CGPoint? = nil

        public init(originalRect: CGRect, originalText: String, text: String, runs: [PDFStyledTextRun]) {
            self.originalRect = originalRect
            self.originalText = originalText
            self.text = text
            self.runs = runs
        }

        /// Whether this line needs rewriting at all.
        public var hasChanged: Bool { displacedByReflow || movedFromOriginal || text != originalText }
    }

    public init(
        id: UUID = UUID(),
        pageIndex: Int,
        baselineRect: CGRect,
        rect: CGRect,
        originalAttributedText: NSAttributedString,
        attributedText: NSAttributedString,
        runs: [PDFStyledTextRun],
        isDeleted: Bool = false,
        isCommitted: Bool = false,
        hiddenDuringEdit: Bool = false,
        sampledBackgroundColor: NSColor = .white
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.baselineRect = baselineRect
        self.rect = rect
        self.originalAttributedText = originalAttributedText
        self.attributedText = attributedText
        self.runs = runs
        self.isDeleted = isDeleted
        self.isCommitted = isCommitted
        self.hiddenDuringEdit = hiddenDuringEdit
        self.sampledBackgroundColor = sampledBackgroundColor
    }
}

/// Manages live PDF Image-Layer and Text-Layer edits for one `PDFDocument` without mutating `PDFPage.annotations`.
@MainActor
public final class PDFImageLayerStore {

    private nonisolated(unsafe) static var storeAssocKey: UInt8 = 0
    private nonisolated(unsafe) static var delegateAssocKey: UInt8 = 0
    private nonisolated(unsafe) static var saveSnapshotAssocKey: UInt8 = 0

    /// Lock-guarded snapshot box so `PDFDocumentSaver.prepareWrite` & `completeWrite` (which can run from
    /// any isolation context) can capture dirty Image-Layer & Text-Layer edits and record saved revisions safely
    /// without conflating read-only prewarm baselines with mutated pages.
    private nonisolated final class SaveSnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sourceURL: URL?
        private var itemsByPage: [Int: [ImageLayerItem]] = [:]
        private var textItemsByPage: [Int: [TextLayerItem]] = [:]
        private var mutationRevisionByPage: [Int: Int] = [:]
        private var savedRevisionByPage: [Int: Int] = [:]
        private var pagesWithEditsInBaseData: Set<Int> = []

        func currentSourceURL() -> URL? {
            lock.lock()
            let u = sourceURL
            lock.unlock()
            return u
        }

        func updateSourceURL(_ url: URL?) {
            lock.lock()
            sourceURL = url?.standardizedFileURL
            lock.unlock()
        }

        func updateImages(_ newItems: [Int: [ImageLayerItem]]) {
            lock.lock()
            itemsByPage = newItems
            lock.unlock()
        }

        func updateTexts(_ newTexts: [Int: [TextLayerItem]]) {
            lock.lock()
            textItemsByPage = newTexts
            lock.unlock()
        }

        func recordMutation(onPage pageIndex: Int) {
            lock.lock()
            mutationRevisionByPage[pageIndex] = (mutationRevisionByPage[pageIndex] ?? 0) + 1
            lock.unlock()
        }

        func markSaved(savedURL: URL, revisions: [Int: Int], bakedPagesOnFullRewrite: Set<Int>?) {
            lock.lock()
            let stdSaved = savedURL.standardizedFileURL
            if sourceURL == nil || sourceURL == stdSaved {
                sourceURL = stdSaved
                for (pageIndex, rev) in revisions {
                    if rev > (savedRevisionByPage[pageIndex] ?? 0) {
                        savedRevisionByPage[pageIndex] = rev
                    }
                }
                if let baked = bakedPagesOnFullRewrite {
                    pagesWithEditsInBaseData = baked
                }
            }
            lock.unlock()
        }

        func hasEditsInBaseData(onPage pageIndex: Int) -> Bool {
            lock.lock()
            let res = pagesWithEditsInBaseData.contains(pageIndex)
            lock.unlock()
            return res
        }

        func hasSavedEdits() -> Bool {
            lock.lock()
            let res = savedRevisionByPage.values.contains { $0 > 0 } || !pagesWithEditsInBaseData.isEmpty
            lock.unlock()
            return res
        }

        func mutatedPages() -> Set<Int> {
            lock.lock()
            let keys = Set(mutationRevisionByPage.keys).union(savedRevisionByPage.keys)
            lock.unlock()
            return keys
        }

        func reset() {
            lock.lock()
            itemsByPage.removeAll()
            textItemsByPage.removeAll()
            mutationRevisionByPage.removeAll()
            savedRevisionByPage.removeAll()
            pagesWithEditsInBaseData.removeAll()
            lock.unlock()
        }

        func snapshot() -> (
            images: [Int: [ImageLayerItem]],
            texts: [Int: [TextLayerItem]],
            mutationRevisions: [Int: Int],
            savedRevisions: [Int: Int]
        ) {
            lock.lock()
            let copy = (itemsByPage, textItemsByPage, mutationRevisionByPage, savedRevisionByPage)
            lock.unlock()
            return copy
        }
    }

    nonisolated struct CapturedSavePlan: @unchecked Sendable {
        let editsByPage: [Int: PDFContentStreamEditor.PageEditPlan]
        let capturedRevisions: [Int: Int]
        let activeEditedPages: Set<Int>
    }

    private nonisolated static func saveSnapshotBox(for document: PDFDocument, createIfNeeded: Bool) -> SaveSnapshotBox? {
        if let existing = objc_getAssociatedObject(document, &saveSnapshotAssocKey) as? SaveSnapshotBox {
            return existing
        }
        guard createIfNeeded else { return nil }
        let box = SaveSnapshotBox()
        objc_setAssociatedObject(document, &saveSnapshotAssocKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return box
    }

    /// Attaches `NativePDFDocumentDelegate` (`classForPage() -> NativePDFPage.self`) and ensures a `PDFImageLayerStore` exists.
    /// Must be called right after instantiating `PDFDocument` (before accessing `page(at:)`) so every page uses `NativePDFPage`.
    @discardableResult
    public static func configureDocument(_ document: PDFDocument, sourceURL: URL? = nil) -> PDFImageLayerStore {
        if objc_getAssociatedObject(document, &delegateAssocKey) == nil {
            let del = NativePDFDocumentDelegate()
            objc_setAssociatedObject(document, &delegateAssocKey, del, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            if document.delegate == nil {
                document.delegate = del
            }
        }
        let s = store(for: document, createIfNeeded: true)!
        if let sourceURL {
            s.updateSourceURL(sourceURL)
        }
        return s
    }

    /// Returns the `PDFImageLayerStore` associated with `document` (creating it if requested).
    public static func store(for document: PDFDocument, createIfNeeded: Bool = false) -> PDFImageLayerStore? {
        if let existing = objc_getAssociatedObject(document, &storeAssocKey) as? PDFImageLayerStore {
            return existing
        }
        guard createIfNeeded else { return nil }
        let created = PDFImageLayerStore(document: document)
        objc_setAssociatedObject(document, &storeAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    private nonisolated static let prewarmQueue = DispatchQueue(
        label: "app.extractinteract.ExtractInteract.ImageLayerPrewarm",
        qos: .utility
    )
    private nonisolated static let livePreviewQueue = DispatchQueue(
        label: "app.extractinteract.ExtractInteract.LivePreviewBuilder",
        qos: .userInteractive
    )

    public weak var document: PDFDocument?
    private nonisolated let saveSnapshotBox: SaveSnapshotBox
    private var baseURL: URL?
    private var mappedBaseData: Data?
    private var itemsByPage: [Int: [ImageLayerItem]] = [:] {
        didSet { saveSnapshotBox.updateImages(itemsByPage) }
    }
    private var textItemsByPage: [Int: [TextLayerItem]] = [:] {
        didSet { saveSnapshotBox.updateTexts(textItemsByPage) }
    }
    private var liveRevisionByPage: [Int: Int] = [:]
    private var liveRebuildGenerationByPage: [Int: Int] = [:]
    private var prewarmedPageStructure: Set<Int> = []
    /// Immutable baseline `.image` hotspots captured per page before any deletes suppress them,
    /// so `⌘Z` Undo of a deleted figure always restores its hotspot cleanly.
    private var baselineImageHotspotsByPage: [Int: [Hotspot]] = [:]

    /// Currently selected Image Layer item in Edit Mode (or freshly pasted), tracked cleanly outside `PDFPage.annotations`.
    public var selectedItemID: UUID? = nil
    public var selectedPageIndex: Int? = nil

    private init(document: PDFDocument) {
        self.document = document
        self.saveSnapshotBox = Self.saveSnapshotBox(for: document, createIfNeeded: true)!
        self.baseURL = document.documentURL
        self.saveSnapshotBox.updateSourceURL(document.documentURL)
    }

    deinit {
        if let doc = document {
            PDFImageLayerLivePageRegistry.shared.clearPages(belongingTo: doc)
        }
        PDFImageLayerLivePageRegistry.shared.purgeDeallocatedPages()
    }

    public func updateSourceURL(_ url: URL) {
        if baseURL?.standardizedFileURL != url.standardizedFileURL {
            baseURL = url
            mappedBaseData = nil
            saveSnapshotBox.updateSourceURL(url)
        }
    }

    /// Ensures a zero-copy mapped (or in-memory serialized) PDF snapshot is available for building live `CGPDFPage` previews.
    func ensureBaseData() -> Data? {
        if let mappedBaseData { return mappedBaseData }
        if let url = baseURL ?? document?.documentURL,
           FileManager.default.fileExists(atPath: url.path),
           let mapped = try? Data(contentsOf: url, options: .mappedIfSafe),
           mapped.count > 64 {
            mappedBaseData = mapped
            return mapped
        }
        if let doc = document,
           let rawData = NativeFreeTextAnnotation.withOffscreenRendering({ doc.dataRepresentation() }),
           rawData.count > 64 {
            mappedBaseData = rawData
            return rawData
        }
        return nil
    }

    /// Called after `PDFDocumentSaver.write` completes so the store stays synchronized with disk rewrites.
    public func didCompleteDiskSave(savedURL: URL, wasFullRewrite: Bool) {
        baseURL = savedURL
        saveSnapshotBox.updateSourceURL(savedURL)
        if wasFullRewrite {
            prewarmedPageStructure.removeAll()
            // Keep baseline cache & reload baseData so future incremental / undo saves match disk xref cleanly.
            if let mapped = try? Data(contentsOf: savedURL, options: .mappedIfSafe), mapped.count > 64 {
                mappedBaseData = mapped
            } else {
                mappedBaseData = nil
            }
        }
    }

    /// Resets Image Layer state (used when reverting to an earlier version or reloading from disk).
    public func reset() {
        itemsByPage.removeAll()
        textItemsByPage.removeAll()
        liveRevisionByPage.removeAll()
        liveRebuildGenerationByPage.removeAll()
        prewarmedPageStructure.removeAll()
        baselineImageHotspotsByPage.removeAll()
        saveSnapshotBox.reset()
        mappedBaseData = nil
        selectedItemID = nil
        selectedPageIndex = nil
        if let doc = document {
            PDFImageLayerLivePageRegistry.shared.clearPages(belongingTo: doc)
            PDFContentStreamEditor.clearBaselines(for: doc)
        }
    }

    /// Pre-warms XRef tables, `/Pages` indices, and tokenized baselines for `pageIndices` off the main thread
    /// so drag liftoff and drop hit cached structures with zero synchronous parsing delay.
    public func prewarmStructureAndBaselines(forPages pageIndices: [Int]) {
        guard let doc = document, doc.pageCount > 0 else { return }
        let validNeeded = pageIndices.filter {
            $0 >= 0 && $0 < doc.pageCount && !prewarmedPageStructure.contains($0)
        }
        guard !validNeeded.isEmpty, let baseData = ensureBaseData() else { return }
        prewarmedPageStructure.formUnion(validNeeded)
        let cacheHandle = PDFContentStreamEditor.documentCache(for: doc)
        Self.prewarmQueue.async {
            PDFContentStreamEditor.prewarmDocumentCache(
                baseData: baseData,
                pageIndices: validNeeded,
                cacheHandle: cacheHandle
            )
        }
    }

    // MARK: - Queries

    public var editedPageIndices: Set<Int> {
        var set = Set(itemsByPage.keys)
        set.formUnion(textItemsByPage.keys)
        set.formUnion(saveSnapshotBox.mutatedPages())
        return set
    }

    public func selectedItem() -> (item: ImageLayerItem, page: PDFPage, pageIndex: Int)? {
        guard let doc = document,
              let sid = selectedItemID,
              let pIdx = selectedPageIndex,
              let item = itemsByPage[pIdx]?.first(where: { $0.id == sid && !$0.isDeleted }),
              let page = doc.page(at: pIdx) else {
            return nil
        }
        return (item, page, pIdx)
    }

    public func clearSelection() {
        selectedItemID = nil
        selectedPageIndex = nil
    }

    public func selectItem(_ itemID: UUID, onPage pageIndex: Int) {
        selectedItemID = itemID
        selectedPageIndex = pageIndex
    }

    public func item(id: UUID, onPage pageIndex: Int) -> ImageLayerItem? {
        itemsByPage[pageIndex]?.first(where: { $0.id == id && !$0.isDeleted })
    }

    public func hasHiddenDragItem(onPage pageIndex: Int) -> Bool {
        // Only an image drag has a temporary drag layer. A transparent text editor
        // needs the patched page background immediately, including while typing.
        itemsByPage[pageIndex]?.contains(where: { $0.hiddenDuringDrag && !$0.isDeleted }) ?? false
    }

    // MARK: - Content-Stream Text Layer Queries & Undoable Mutations

    public func textItem(id: UUID, onPage pageIndex: Int) -> TextLayerItem? {
        textItemsByPage[pageIndex]?.first(where: { $0.id == id && !$0.isDeleted })
    }

    public func textItems(onPage pageIndex: Int) -> [TextLayerItem] {
        (textItemsByPage[pageIndex] ?? []).filter { !$0.isDeleted && $0.isCommitted }
    }

    /// Returns all committed content-stream text items on `pageIndex`, including deleted items so
    /// live search can suppress their replaced baseline rects until the document is rewritten on disk.
    public func allCommittedTextItems(onPage pageIndex: Int) -> [TextLayerItem] {
        (textItemsByPage[pageIndex] ?? []).filter { $0.isCommitted }
    }

    public func textItem(at pagePoint: CGPoint, on page: PDFPage) -> TextLayerItem? {
        guard let doc = document else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        let items = textItemsByPage[pageIndex] ?? []
        for item in items.reversed() where !item.isDeleted && item.isCommitted && !item.hiddenDuringEdit {
            if item.rect.insetBy(dx: -4, dy: -4).contains(pagePoint) {
                return item
            }
        }
        return nil
    }

    /// Returns `true` when `pagePoint` falls inside the original `baselineRect` of an already-committed
    /// `TextLayerItem` (whose native PDF glyphs were already edited, moved, or deleted).
    public func hasConsumedOriginalText(at pagePoint: CGPoint, on page: PDFPage) -> Bool {
        guard let doc = document else { return false }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return false }
        let items = textItemsByPage[pageIndex] ?? []
        return items.contains { item in
            item.isCommitted
                && item.baselineRect.width > 0.5
                && item.baselineRect.height > 0.5
                && item.baselineRect.insetBy(dx: -2, dy: -2).contains(pagePoint)
        }
    }

    /// Begins editing an existing PDF text region in place: immediately hides the original native PDF glyphs
    /// on `NativePDFPage` without adding any annotation or white-out box.
    @discardableResult
    /// `blockLines` describes the paragraph's individual lines when a whole paragraph is being
    /// edited, so that on save only the lines that changed are rewritten. Omit it for a
    /// single-line edit.
    public func beginTextEdit(
        forOriginalRect baselineRect: CGRect,
        attributedText: NSAttributedString,
        on page: PDFPage,
        sampledBackgroundColor: NSColor? = nil,
        blockLines: [TextLayerItem.BlockLine] = [],
        blockIsJustified: Bool = false,
        blockMeasure: CGFloat = 0
    ) -> TextLayerItem? {
        guard let doc = document else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return nil }

        // If an active committed TextLayerItem already lives at this rect, reopen it directly
        // Only the same text counts as "already being edited": the middle of the line asked for
        // must lie inside that edit. Merely touching it (lines are often less than three points
        // apart) used to reopen the neighbouring line's edit instead of this one.
        let requestedMiddle = CGPoint(x: baselineRect.midX, y: baselineRect.midY)
        if var list = textItemsByPage[pageIndex],
           let existingIdx = list.firstIndex(where: {
               !$0.isDeleted && ($0.rect.insetBy(dx: -1, dy: -1).contains(requestedMiddle)
                   || ($0.baselineRect.width > 0.5 && $0.baselineRect.insetBy(dx: -1, dy: -1).contains(requestedMiddle)))
           }) {
            list[existingIdx].hiddenDuringEdit = true
            textItemsByPage[pageIndex] = list
            rebuildLivePage(at: pageIndex, didMutateDocument: false)
            return list[existingIdx]
        }

        let bg = sampledBackgroundColor ?? PDFAnnotationEngine.sampleBackgroundColor(on: page, around: baselineRect)
        let copyAttr = NSAttributedString(attributedString: attributedText)
        var item = TextLayerItem(
            id: UUID(),
            pageIndex: pageIndex,
            baselineRect: baselineRect,
            rect: baselineRect,
            originalAttributedText: copyAttr,
            attributedText: copyAttr,
            runs: [],
            isDeleted: false,
            isCommitted: false,
            hiddenDuringEdit: true,
            sampledBackgroundColor: bg
        )
        item.blockLines = blockLines
        item.blockIsJustified = blockIsJustified
        item.blockMeasure = blockMeasure

        // Hiding the text while it is typed over is already an edit of the page. If clearing this
        // rect would take anything else with it, refuse now, before anything has been shown.
        lastTextEditRefusal = nil
        let verdict = textEditVerdict(onPage: pageIndex, with: item)
        guard let verdict, verdict.isSafe else {
            let reason = verdict?.explanation ?? "This text can't be edited here."
            lastTextEditRefusal = reason
            imageLayerLog.notice("Refused to open text for editing")
            return nil
        }

        textItemsByPage[pageIndex, default: []].append(item)
        rebuildLivePage(at: pageIndex, didMutateDocument: false)
        return item
    }

    /// Why the most recent text edit was refused, in words for the person editing.
    public private(set) var lastTextEditRefusal: String?

    /// What a commit did.
    public enum TextEditCommitOutcome: Equatable {
        case committed
        /// Nothing changed: the edit would not have read back correctly. The item is left exactly
        /// as it was, still hidden if it was being edited, so the caller decides what happens next.
        case refused(String)
    }

    /// How the page's text edits would read back if `candidate` took the place of the item with
    /// its id. `nil` when the page could not be patched at all, which counts as unsafe.
    func textEditVerdict(onPage pageIndex: Int, with candidate: TextLayerItem) -> PDFContentStreamEditor.TextEditVerdict? {
        guard let doc = document, let baseData = ensureBaseData() else { return nil }
        var texts = textItemsByPage[pageIndex] ?? []
        if let index = texts.firstIndex(where: { $0.id == candidate.id }) {
            texts[index] = candidate
        } else {
            texts.append(candidate)
        }
        let plan = Self.editPlan(from: itemsByPage[pageIndex] ?? [], textItems: texts, forDiskSave: false)
        return PDFContentStreamEditor.evaluateTextEdits(
            onPage: pageIndex,
            plan: plan,
            againstBaseData: baseData,
            cacheHandle: PDFContentStreamEditor.documentCache(for: doc)
        )
    }

    /// Re-opens an already-committed `TextLayerItem` for inline typing, hiding its rendered content-stream glyphs while editing.
    @discardableResult
    public func beginReeditingTextItem(id: UUID, onPage pageIndex: Int) -> TextLayerItem? {
        guard var list = textItemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return nil }
        list[idx].hiddenDuringEdit = true
        textItemsByPage[pageIndex] = list
        rebuildLivePage(at: pageIndex, didMutateDocument: false)
        return list[idx]
    }

    /// Restores a text item cleanly when editing ends without any changes (zero dirty flag, zero Undo noise).
    public func cancelOrRestoreUnchangedTextEdit(id: UUID, onPage pageIndex: Int) {
        guard var list = textItemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        if !list[idx].isCommitted {
            list.remove(at: idx)
            if list.isEmpty {
                textItemsByPage.removeValue(forKey: pageIndex)
            } else {
                textItemsByPage[pageIndex] = list
            }
        } else {
            list[idx].hiddenDuringEdit = false
            textItemsByPage[pageIndex] = list
        }
        rebuildLivePage(at: pageIndex, didMutateDocument: false)
    }

    /// Commits edited rich text runs directly into the PDF content stream with full `⌘Z` Undo/Redo support.
    @discardableResult
    public func commitTextEdit(
        id: UUID,
        onPage pageIndex: Int,
        attributedText: NSAttributedString,
        runs: [PDFStyledTextRun],
        newRect: CGRect,
        isDeleted: Bool = false,
        lineResults: [(text: String, runs: [PDFStyledTextRun])] = [],
        coverRect: CGRect? = nil,
        undoManager: UndoManager?,
        willRegisterUndo: (() -> Void)? = nil
    ) -> TextEditCommitOutcome {
        guard var list = textItemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == id }) else {
            return .refused("The text being edited is no longer on this page.")
        }
        var previous = list[idx]
        previous.hiddenDuringEdit = false
        let wasCommitted = previous.isCommitted

        var updated = list[idx]
        updated.attributedText = NSAttributedString(attributedString: attributedText)
        updated.runs = isDeleted ? [] : runs
        updated.rect = newRect
        updated.isDeleted = isDeleted
        updated.isCommitted = true
        updated.hiddenDuringEdit = false
        if let coverRect {
            // Cover & Retype: written as one piece over a mask, never line by line.
            updated.coversOriginal = true
            updated.coverRect = coverRect
        }

        // Fold the per-line results back onto the paragraph's lines. Reflow can change how many
        // lines there are; from the first line whose text differs, every later line is treated as
        // changed, because its content has moved even if the words look familiar.
        if !updated.blockLines.isEmpty && !isDeleted {
            // Comparing each line's text is enough to catch reflow on its own: if an edit pushes a
            // word onto the next line or pulls one up, that line's text differs and so it counts
            // as changed. Marking every line after an edit as changed regardless would rewrite
            // the whole paragraph and defeat the point of working line by line.
            var mutated = updated.blockLines
            for index in mutated.indices {
                if index < lineResults.count {
                    mutated[index].text = lineResults[index].text
                    mutated[index].runs = lineResults[index].runs
                } else {
                    // The paragraph lost this line: it must be cleared, not left behind.
                    mutated[index].text = ""
                    mutated[index].runs = []
                    mutated[index].displacedByReflow = true
                }
            }
            // Any lines beyond the original count are carried by the last line's runs, which the
            // write-back positions absolutely, so nothing is lost.
            if lineResults.count > mutated.count, var last = mutated.indices.last.map({ mutated[$0] }) {
                let overflow = lineResults[mutated.count...].flatMap(\.runs)
                last.runs.append(contentsOf: overflow)
                last.text += lineResults[mutated.count...].map(\.text).joined()
                mutated[mutated.count - 1] = last
            }
            updated.blockLines = mutated
        } else if isDeleted {
            for index in updated.blockLines.indices {
                updated.blockLines[index].text = ""
                updated.blockLines[index].runs = []
            }
        }

        // Read the page back with this edit in place AND build the live patch once so committing
        // does not patch and verify the page twice synchronously on @MainActor.
        lastTextEditRefusal = nil
        if !isDeleted, lineResults.contains(where: { line in
            PDFFontEncoder.containsRTL(line.text) &&
                (line.runs.count != 1 || line.runs.first?.canShapeBidiLine != true)
        }) {
            let reason = PDFContentStreamEditor.TextEditVerdict.bidiStyleExplanation
            lastTextEditRefusal = reason
            return .refused(reason)
        }
        var textsWithCandidate = list
        textsWithCandidate[idx] = updated
        let plan = Self.editPlan(from: itemsByPage[pageIndex] ?? [], textItems: textsWithCandidate, forDiskSave: false)
        let evalResult: (verdict: PDFContentStreamEditor.TextEditVerdict?, patch: PDFContentStreamEditor.LivePreviewPatch?)
        if let doc = document, let baseData = ensureBaseData() {
            evalResult = PDFContentStreamEditor.evaluateAndBuildLivePreviewPatch(
                onPage: pageIndex,
                editsByPage: [pageIndex: plan],
                againstBaseData: baseData,
                cacheHandle: PDFContentStreamEditor.documentCache(for: doc)
            )
        } else {
            evalResult = (nil, nil)
        }
        guard let verdict = evalResult.verdict, verdict.isSafe else {
            let reason = evalResult.verdict?.explanation ?? "This text can't be rewritten safely."
            lastTextEditRefusal = reason
            imageLayerLog.notice("Refused text edit")
            return .refused(reason)
        }

        list[idx] = updated
        textItemsByPage[pageIndex] = list

        // Only now, with the edit accepted, may the caller open its undo group: a group closed
        // with nothing in it still costs the user a ⌘Z that appears to do nothing.
        willRegisterUndo?()
        registerTextItemUndo(
            itemID: id,
            onPage: pageIndex,
            previous: wasCommitted ? previous : nil,
            updated: updated,
            actionName: isDeleted ? "Delete Slide Text" : "Edit Slide Text",
            undoManager: undoManager
        )
        applyPrebuiltLivePagePatch(evalResult.patch, at: pageIndex, didMutateDocument: true)
        return .committed
    }

    /// Translates a committed content-stream text item cleanly by `(dx, dy)` in PDF page space
    /// (original spot remains completely clear; new spot is 100% transparent).
    public func moveTextItem(
        id: UUID,
        onPage pageIndex: Int,
        deltaX: CGFloat,
        deltaY: CGFloat,
        undoManager: UndoManager?
    ) {
        guard abs(deltaX) > 0.1 || abs(deltaY) > 0.1,
              var list = textItemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == id && !$0.isDeleted && $0.isCommitted }) else { return }
        let previous = list[idx]
        var updated = previous
        updated.rect = previous.rect.offsetBy(dx: deltaX, dy: deltaY)
        updated.runs = previous.runs.map { $0.translatedBy(dx: deltaX, dy: deltaY) }
        if !updated.blockLines.isEmpty {
            updated.blockLines = updated.blockLines.map { line in
                var movedLine = line
                if !movedLine.runs.isEmpty {
                    movedLine.runs = movedLine.runs.map { $0.translatedBy(dx: deltaX, dy: deltaY) }
                } else if !movedLine.text.isEmpty {
                    let hit = movedLine.originalRect.insetBy(dx: -4, dy: -6)
                    movedLine.runs = previous.runs
                        .filter { hit.contains(CGPoint(x: $0.x, y: $0.baselineY)) }
                        .map { $0.translatedBy(dx: deltaX, dy: deltaY) }
                }
                movedLine.movedFromOriginal = true
                return movedLine
            }
        }
        updated.hiddenDuringEdit = false
        updated.wasMoved = true
        list[idx] = updated
        textItemsByPage[pageIndex] = list

        registerTextItemUndo(
            itemID: id,
            onPage: pageIndex,
            previous: previous,
            updated: updated,
            actionName: "Move Slide Text",
            undoManager: undoManager
        )
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
    }

    /// Deletes a committed `TextLayerItem` from the PDF content stream (Undoable via `⌘Z`).
    public func deleteTextItem(id: UUID, onPage pageIndex: Int, undoManager: UndoManager?) {
        guard var list = textItemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        var previous = list[idx]
        previous.hiddenDuringEdit = false
        let wasCommitted = previous.isCommitted
        var updated = previous
        updated.isDeleted = true
        updated.runs = []
        updated.isCommitted = true
        updated.hiddenDuringEdit = false
        list[idx] = updated
        textItemsByPage[pageIndex] = list

        registerTextItemUndo(
            itemID: id,
            onPage: pageIndex,
            previous: wasCommitted ? previous : nil,
            updated: updated,
            actionName: "Delete Slide Text",
            undoManager: undoManager
        )
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
    }

    private func registerTextItemUndo(
        itemID: UUID,
        onPage pageIndex: Int,
        previous: TextLayerItem?,
        updated: TextLayerItem,
        actionName: String,
        undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: actionName) { um in
            um.registerUndo(withTarget: self) { store in
                var list = store.textItemsByPage[pageIndex] ?? []
                if let prev = previous {
                    if let idx = list.firstIndex(where: { $0.id == itemID }) {
                        list[idx] = prev
                    } else {
                        list.append(prev)
                    }
                    store.textItemsByPage[pageIndex] = list
                } else {
                    list.removeAll { $0.id == itemID }
                    if list.isEmpty {
                        store.textItemsByPage.removeValue(forKey: pageIndex)
                    } else {
                        store.textItemsByPage[pageIndex] = list
                    }
                }
                store.rebuildLivePage(at: pageIndex, didMutateDocument: true)

                um.registerUndo(withTarget: store) { redoStore in
                    var redoList = redoStore.textItemsByPage[pageIndex] ?? []
                    if let idx = redoList.firstIndex(where: { $0.id == itemID }) {
                        redoList[idx] = updated
                    } else {
                        redoList.append(updated)
                    }
                    redoStore.textItemsByPage[pageIndex] = redoList
                    redoStore.registerTextItemUndo(
                        itemID: itemID,
                        onPage: pageIndex,
                        previous: previous,
                        updated: updated,
                        actionName: actionName,
                        undoManager: um
                    )
                    redoStore.rebuildLivePage(at: pageIndex, didMutateDocument: true)
                }
            }
        }
    }

    /// Returns all currently active (non-deleted, non-hidden-during-drag) tracked `ImageLayerItem`s on `pageIndex`.
    public func nonDeletedItems(onPage pageIndex: Int) -> [ImageLayerItem] {
        (itemsByPage[pageIndex] ?? []).filter { !$0.isDeleted && !$0.hiddenDuringDrag }
    }

    public func item(at pagePoint: CGPoint, on page: PDFPage) -> ImageLayerItem? {
        guard let doc = document else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        let items = itemsByPage[pageIndex] ?? []
        var best: ImageLayerItem? = nil
        var bestArea = CGFloat.greatestFiniteMagnitude
        for item in items.reversed() where !item.isDeleted && !item.hiddenDuringDrag {
            guard item.contains(pagePoint) else { continue }
            let area = item.rect.width * item.rect.height
            let tied = abs(area - bestArea) < 1e-6
            let paintedLater = (item.sourceHotspot?.drawIndex ?? -1) > (best?.sourceHotspot?.drawIndex ?? -1)
            if tied ? paintedLater : area < bestArea {
                bestArea = area
                best = item
            }
        }
        return best
    }

    public func existingItem(for hotspot: Hotspot, on pageIndex: Int) -> ImageLayerItem? {
        itemsByPage[pageIndex]?.first { item in
            (item.sourceHotspot?.id ?? item.id) == hotspot.id
        }
    }

    /// Computes live `.image` hotspots for `pageIndex`: filters out moved/deleted baseline hotspots
    /// and exposes current moved/resized/inserted items at their live locations.
    public func liveImageHotspots(on page: PDFPage, pageIndex: Int, baseHotspots: [Hotspot]) -> [Hotspot] {
        let tracked = itemsByPage[pageIndex] ?? []
        let trackedItemIDs = Set(tracked.map(\.id))
        // Record untouched source baseline hotspots so Undo-of-Delete can always recover them later.
        var cachedBaseline = baselineImageHotspotsByPage[pageIndex] ?? []
        var cachedIDs = Set(cachedBaseline.map(\.id))
        for h in baseHotspots where !trackedItemIDs.contains(h.id) && !cachedIDs.contains(h.id) {
            cachedBaseline.append(h)
            cachedIDs.insert(h.id)
        }
        for item in tracked where !item.isInserted {
            if let source = item.sourceHotspot, !cachedIDs.contains(source.id) {
                cachedBaseline.append(source)
                cachedIDs.insert(source.id)
            }
        }
        if !cachedBaseline.isEmpty {
            baselineImageHotspotsByPage[pageIndex] = cachedBaseline
        }

        let effectiveBase = cachedBaseline.isEmpty ? baseHotspots : cachedBaseline
        if tracked.isEmpty {
            return effectiveBase
        }
        let pageBounds = page.bounds(for: .mediaBox)
        let trackedIDs = Set(tracked.flatMap { [$0.id, $0.sourceHotspot?.id].compactMap { $0 } })
        let modifiedSources = tracked.filter { $0.isModifiedFromBaseline && !$0.isInserted }
        var result = effectiveBase.filter { h in
            if trackedIDs.contains(h.id) { return false }
            // A rescan assigns fresh UUIDs. Suppress the same placement at the old
            // position, never a different photo that happened to overlap it.
            let hr = h.pdfRect(in: pageBounds, rotation: page.rotation)
            return !modifiedSources.contains { item in
                guard let source = item.sourceHotspot, source.imageName == h.imageName,
                      source.formPath == h.formPath, source.isVectorGraphic == h.isVectorGraphic else { return false }
                if let first = source.drawIndex, let second = h.drawIndex, first != second { return false }
                let original = item.baselineRect
                return abs(hr.minX - original.minX) < 0.5 && abs(hr.minY - original.minY) < 0.5
                    && abs(hr.width - original.width) < 0.5 && abs(hr.height - original.height) < 0.5
            }
        }

        for item in tracked where !item.isDeleted {
            result.append(item.hotspotRepresentation(on: page, pageIndex: pageIndex))
        }
        return result
    }

    // MARK: - Creating / Mutating Items (Undoable)

    /// Ensures a baseline PDF hotspot has a registered `ImageLayerItem` without marking the document dirty
    /// or pushing an Undo step until geometry actually changes or the figure is deleted.
    public func ensureItem(for hotspot: Hotspot, on page: PDFPage, extractedImage: NSImage) -> ImageLayerItem? {
        guard let doc = document else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return nil }

        if let existing = itemsByPage[pageIndex]?.first(where: { !$0.isDeleted && ($0.sourceHotspot?.id ?? $0.id) == hotspot.id }) {
            return existing
        }

        let pageBounds = page.bounds(for: .mediaBox)
        let pdfRect = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
        let bgColor: NSColor = (hotspot.isVectorGraphic || hotspot.imageName == nil)
            ? PDFAnnotationEngine.sampleBackgroundColor(on: page, around: pdfRect)
            : .white
        let item = ImageLayerItem(
            id: hotspot.id,
            pageIndex: pageIndex,
            sourceHotspot: hotspot,
            baselineRect: pdfRect,
            rect: pdfRect,
            cgImage: PDFAnnotationEngine.fullResolutionCGImage(from: extractedImage),
            isVectorSource: hotspot.isVectorGraphic,
            isDeleted: false,
            isInserted: false,
            sampledBackgroundColor: bgColor
        )
        itemsByPage[pageIndex, default: []].append(item)
        selectedItemID = item.id
        selectedPageIndex = pageIndex
        return item
    }

    /// Toggles temporary invisibility of the actively dragged/resized figure on `NativePDFPage` while the overlay draws the 120fps sprite.
    public func setInteractiveDragHidden(_ hidden: Bool, itemID: UUID, onPage pageIndex: Int) {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID }) else { return }
        guard list[idx].hiddenDuringDrag != hidden else { return }
        list[idx].hiddenDuringDrag = hidden
        itemsByPage[pageIndex] = list
        rebuildLivePage(at: pageIndex, didMutateDocument: false)
    }

    /// Captures the currently applied live page backing + expected revision for instant no-op click restoration.
    func capturePreDragLivePageState(onPage pageIndex: Int) -> (snapshot: PDFImageLayerLivePageRegistry.LivePageSnapshot, committedRevision: Int)? {
        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else { return nil }
        return (
            PDFImageLayerLivePageRegistry.shared.snapshot(for: page),
            liveRevisionByPage[pageIndex] ?? 0
        )
    }

    /// Interactive async variant of `setInteractiveDragHidden(true)` used on `mouseDown` so `buildLivePreviewPatch`
    /// and `makeCGPDFDocument()` execute off `@MainActor` while `dragSpriteLayer` covers the figure at rest.
    public func setInteractiveDragHiddenInteractive(_ hidden: Bool, itemID: UUID, onPage pageIndex: Int, onLivePageApplied: (() -> Void)? = nil) {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID }) else { return }
        guard list[idx].hiddenDuringDrag != hidden else {
            onLivePageApplied?()
            return
        }
        list[idx].hiddenDuringDrag = hidden
        itemsByPage[pageIndex] = list
        scheduleAsyncLivePageRebuild(at: pageIndex, didMutateDocument: false, onLivePageApplied: onLivePageApplied)
    }

    /// Restores a page immediately when a `mouseDown` pre-hide ends in a plain click without dragging.
    /// Returns `true` if a live tile handoff invalidation was scheduled and needs `TileSwapObserver`.
    @discardableResult
    func restoreAfterNoOpClick(
        itemID: UUID,
        onPage pageIndex: Int,
        preClickSnapshot: PDFImageLayerLivePageRegistry.LivePageSnapshot?,
        expectedCommittedRevision: Int
    ) -> Bool {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID }) else { return false }
        list[idx].hiddenDuringDrag = false
        itemsByPage[pageIndex] = list

        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else { return false }

        // Cancel any in-flight mouseDown hide rebuild immediately.
        let nextGen = (liveRebuildGenerationByPage[pageIndex] ?? 0) + 1
        liveRebuildGenerationByPage[pageIndex] = nextGen

        let currentLiveEntry = PDFImageLayerLivePageRegistry.shared.entry(for: page)
        let currentToken = PDFImageLayerLivePageRegistry.shared.currentRenderToken(for: page)
        let didApplyHideTile = (preClickSnapshot != nil && currentToken != preClickSnapshot!.renderToken)
            || (preClickSnapshot == nil && currentLiveEntry != nil)

        // If the async mouseDown hide hadn't even swapped onto NativePDFPage yet, no tile invalidation is needed!
        guard didApplyHideTile else {
            return false
        }

        if let preClickSnapshot,
           preClickSnapshot.revision == expectedCommittedRevision {
            liveRevisionByPage[pageIndex] = preClickSnapshot.revision
            PDFImageLayerLivePageRegistry.shared.restoreSnapshot(preClickSnapshot, for: page)
            NotificationCenter.default.post(
                name: .PDFImageLayerDidChange,
                object: doc,
                userInfo: ["pageIndex": pageIndex, "didMutateDocument": false]
            )
        } else {
            scheduleAsyncLivePageRebuild(at: pageIndex, didMutateDocument: false, onLivePageApplied: nil)
        }
        return true
    }

    /// Interactive async variant of `commitMoveOrResize`: updates state & Undo synchronously in `< 0.05 ms`,
    /// builds `CGPDFDocument` off `@MainActor`, and invokes `onLivePageApplied` when ready for `TileSwapObserver`.
    public func commitMoveOrResizeInteractive(
        itemID: UUID,
        onPage pageIndex: Int,
        from oldRect: CGRect,
        to newRect: CGRect,
        undoManager: UndoManager?,
        onLivePageApplied: (() -> Void)? = nil
    ) {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID }) else {
            onLivePageApplied?()
            return
        }
        list[idx].hiddenDuringDrag = false
        list[idx].rect = newRect
        itemsByPage[pageIndex] = list
        selectedItemID = itemID
        selectedPageIndex = pageIndex

        if let undoManager {
            let isResize = abs(oldRect.width - newRect.width) > 0.5 || abs(oldRect.height - newRect.height) > 0.5
            performUndoRegistration(undoManager, actionName: isResize ? "Resize Figure" : "Move Figure") { um in
                um.registerUndo(withTarget: self) { store in
                    store.commitMoveOrResize(
                        itemID: itemID,
                        onPage: pageIndex,
                        from: newRect,
                        to: oldRect,
                        undoManager: um
                    )
                }
            }
        }

        scheduleAsyncLivePageRebuild(at: pageIndex, didMutateDocument: true, onLivePageApplied: onLivePageApplied)
    }

    /// Commits a move or resize operation in the Image Layer with full Undo/Redo support.
    public func commitMoveOrResize(
        itemID: UUID,
        onPage pageIndex: Int,
        from oldRect: CGRect,
        to newRect: CGRect,
        undoManager: UndoManager?
    ) {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID }) else { return }
        list[idx].hiddenDuringDrag = false
        list[idx].rect = newRect
        itemsByPage[pageIndex] = list
        selectedItemID = itemID
        selectedPageIndex = pageIndex

        if let undoManager {
            let isResize = abs(oldRect.width - newRect.width) > 0.5 || abs(oldRect.height - newRect.height) > 0.5
            performUndoRegistration(undoManager, actionName: isResize ? "Resize Figure" : "Move Figure") { um in
                um.registerUndo(withTarget: self) { store in
                    store.commitMoveOrResize(
                        itemID: itemID,
                        onPage: pageIndex,
                        from: newRect,
                        to: oldRect,
                        undoManager: um
                    )
                }
            }
        }

        rebuildLivePage(at: pageIndex, didMutateDocument: true)
    }

    // MARK: - Z-Order Layering & Background Removal

    public enum LayerAdjustDirection: Sendable {
        case bringForward
        case sendBackward
        case bringToFront
        case sendToBack
    }

    /// Sets a figure's explicit Z-order layer placement relative to native page content with Undo/Redo support.
    @discardableResult
    public func setLayerPlacement(
        _ placement: PDFElementLayerPlacement,
        zOrder: Int,
        itemID: UUID,
        onPage pageIndex: Int,
        undoManager: UndoManager?
    ) -> Bool {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID && !$0.isDeleted }) else {
            return false
        }
        let prevPlacement = list[idx].layerPlacement
        let prevZOrder = list[idx].zOrder
        guard prevPlacement != placement || prevZOrder != zOrder else { return false }

        list[idx].layerPlacement = placement
        list[idx].zOrder = zOrder
        itemsByPage[pageIndex] = list
        selectedItemID = itemID
        selectedPageIndex = pageIndex

        if let undoManager {
            let actionTitle: String
            switch placement {
            case .behindContent: actionTitle = "Send Figure Behind Content"
            case .inFrontOfContent: actionTitle = "Bring Figure to Front"
            case .auto: actionTitle = "Change Figure Layer Order"
            }
            performUndoRegistration(undoManager, actionName: actionTitle) { um in
                um.registerUndo(withTarget: self) { store in
                    _ = store.setLayerPlacement(
                        prevPlacement,
                        zOrder: prevZOrder,
                        itemID: itemID,
                        onPage: pageIndex,
                        undoManager: um
                    )
                }
            }
        }

        rebuildLivePage(at: pageIndex, didMutateDocument: true)
        return true
    }

    /// Adjusts a figure's relative layer order (forward, backward, to front, or to back) with Undo/Redo.
    @discardableResult
    public func adjustLayerOrder(
        _ direction: LayerAdjustDirection,
        itemID: UUID,
        onPage pageIndex: Int,
        undoManager: UndoManager?
    ) -> Bool {
        let items = nonDeletedItems(onPage: pageIndex)
        guard let target = items.first(where: { $0.id == itemID }) else { return false }
        let minZ = items.map(\.zOrder).min() ?? 0
        let maxZ = items.map(\.zOrder).max() ?? 0

        let nextPlacement: PDFElementLayerPlacement
        let nextZOrder: Int
        switch direction {
        case .sendToBack:
            nextPlacement = .behindContent
            nextZOrder = min(-1, minZ - 1)
        case .bringToFront:
            nextPlacement = .inFrontOfContent
            nextZOrder = max(1, maxZ + 1)
        case .sendBackward:
            let frontOthers = items.filter {
                $0.id != itemID && ($0.layerPlacement == .inFrontOfContent || ($0.layerPlacement == .auto && $0.isInserted))
            }
            if target.layerPlacement == .inFrontOfContent || (target.layerPlacement == .auto && target.isInserted) {
                if let lowerFront = frontOthers.filter({ $0.zOrder < target.zOrder }).max(by: { $0.zOrder < $1.zOrder }) {
                    nextPlacement = .inFrontOfContent
                    nextZOrder = lowerFront.zOrder - 1
                } else {
                    nextPlacement = .behindContent
                    nextZOrder = min(-1, minZ - 1)
                }
            } else if target.layerPlacement == .auto {
                nextPlacement = .behindContent
                nextZOrder = min(-1, minZ - 1)
            } else {
                nextPlacement = .behindContent
                nextZOrder = target.zOrder - 1
            }
        case .bringForward:
            let behindOthers = items.filter { $0.id != itemID && $0.layerPlacement == .behindContent }
            if target.layerPlacement == .behindContent {
                if let higherBehind = behindOthers.filter({ $0.zOrder > target.zOrder }).min(by: { $0.zOrder < $1.zOrder }) {
                    nextPlacement = .behindContent
                    nextZOrder = higherBehind.zOrder + 1
                } else {
                    nextPlacement = .inFrontOfContent
                    nextZOrder = max(1, maxZ + 1)
                }
            } else if target.layerPlacement == .auto && !target.isInserted {
                nextPlacement = .inFrontOfContent
                nextZOrder = max(1, maxZ + 1)
            } else {
                nextPlacement = .inFrontOfContent
                nextZOrder = target.zOrder + 1
            }
        }

        return setLayerPlacement(
            nextPlacement,
            zOrder: nextZOrder,
            itemID: itemID,
            onPage: pageIndex,
            undoManager: undoManager
        )
    }

    /// Removes a figure's border-connected white/uniform background with 1 px edge feathering (Undoable via ⌘Z).
    @discardableResult
    public func makeBackgroundTransparent(
        itemID: UUID,
        onPage pageIndex: Int,
        page: PDFPage?,
        undoManager: UndoManager?
    ) -> Bool {
        guard var list = itemsByPage[pageIndex],
              let idx = list.firstIndex(where: { $0.id == itemID && !$0.isDeleted }) else {
            return false
        }

        let resolvedPage = page ?? document?.page(at: pageIndex)
        let sourceCG: CGImage?
        if let existingCG = list[idx].cgImage {
            sourceCG = existingCG
        } else if let spot = list[idx].sourceHotspot,
                  let resolvedPage,
                  let extracted = NativePDFExtractor.shared.extractImage(for: spot, on: resolvedPage) {
            sourceCG = PDFAnnotationEngine.fullResolutionCGImage(from: extracted)
        } else if let resolvedPage {
            let extracted = NativePDFExtractor.shared.renderRetinaCrop(page: resolvedPage, cropRect: list[idx].rect)
            sourceCG = PDFAnnotationEngine.fullResolutionCGImage(from: extracted)
        } else {
            sourceCG = nil
        }

        guard let sourceCG,
              let transparentCG = AcceleratedImageOps.removeWhiteOrEdgeBackground(from: sourceCG) else {
            return false
        }

        let previousCG = list[idx].cgImage
        let previousCustom = list[idx].hasCustomImageReplacement
        list[idx].cgImage = transparentCG
        list[idx].hasCustomImageReplacement = true
        itemsByPage[pageIndex] = list
        selectedItemID = itemID
        selectedPageIndex = pageIndex

        registerCustomImageUndo(
            itemID: itemID,
            onPage: pageIndex,
            previousCGImage: previousCG,
            previousCustomFlag: previousCustom,
            actionName: "Make Background Transparent",
            undoManager: undoManager
        )
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
        return true
    }

    private func registerCustomImageUndo(
        itemID: UUID,
        onPage pageIndex: Int,
        previousCGImage: CGImage?,
        previousCustomFlag: Bool,
        actionName: String,
        undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: actionName) { um in
            um.registerUndo(withTarget: self) { store in
                guard var list = store.itemsByPage[pageIndex],
                      let idx = list.firstIndex(where: { $0.id == itemID }) else { return }
                let redoCG = list[idx].cgImage
                let redoCustom = list[idx].hasCustomImageReplacement
                list[idx].cgImage = previousCGImage
                list[idx].hasCustomImageReplacement = previousCustomFlag
                store.itemsByPage[pageIndex] = list
                store.selectedItemID = itemID
                store.selectedPageIndex = pageIndex
                store.registerCustomImageUndo(
                    itemID: itemID,
                    onPage: pageIndex,
                    previousCGImage: redoCG,
                    previousCustomFlag: redoCustom,
                    actionName: actionName,
                    undoManager: um
                )
                store.rebuildLivePage(at: pageIndex, didMutateDocument: true)
            }
        }
    }

    /// Deletes either an already-tracked item or a baseline PDF hotspot from the Image Layer (Undoable via ⌘Z).
    public func deleteItemOrHotspot(
        itemID: UUID? = nil,
        hotspot: Hotspot? = nil,
        on page: PDFPage,
        undoManager: UndoManager?
    ) {
        guard let doc = document else { return }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return }

        var list = itemsByPage[pageIndex] ?? []
        var targetIndex: Int?
        if let itemID {
            targetIndex = list.firstIndex(where: { $0.id == itemID && !$0.isDeleted })
        }
        if targetIndex == nil, let hotspot {
            targetIndex = list.firstIndex(where: { ($0.sourceHotspot?.id ?? $0.id) == hotspot.id && !$0.isDeleted })
        }

        if let idx = targetIndex {
            let previousItem = list[idx]
            list[idx].isDeleted = true
            list[idx].hiddenDuringDrag = false
            itemsByPage[pageIndex] = list
            if selectedItemID == previousItem.id {
                clearSelection()
            }
            registerRestoreUndo(for: previousItem, onPage: pageIndex, actionName: "Delete Figure from Slide", undoManager: undoManager)
            rebuildLivePage(at: pageIndex, didMutateDocument: true)
            return
        }

        guard let hotspot else { return }
        let pageBounds = page.bounds(for: .mediaBox)
        let pdfRect = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
        let bgColor: NSColor = (hotspot.isVectorGraphic || hotspot.imageName == nil)
            ? PDFAnnotationEngine.sampleBackgroundColor(on: page, around: pdfRect)
            : .white
        let item = ImageLayerItem(
            id: hotspot.id,
            pageIndex: pageIndex,
            sourceHotspot: hotspot,
            baselineRect: pdfRect,
            rect: pdfRect,
            cgImage: nil,
            isVectorSource: hotspot.isVectorGraphic,
            isDeleted: true,
            isInserted: false,
            sampledBackgroundColor: bgColor
        )
        list.append(item)
        itemsByPage[pageIndex] = list
        if selectedItemID == item.id {
            clearSelection()
        }
        registerDeleteBaselineUndo(itemID: item.id, onPage: pageIndex, undoManager: undoManager)
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
    }

    /// Inserts a pasted or dropped raster image directly into the Image Layer (never adds a `.stamp` PDFAnnotation).
    /// When `preferredPointSize` is provided (e.g. copying a figure from another slide), preserves its exact
    /// PDF point dimensions (clamped proportionally only if larger than the target slide).
    @discardableResult
    public func insertImage(
        _ image: NSImage,
        cgImage explicitCGImage: CGImage? = nil,
        preferredPointSize: CGSize? = nil,
        on page: PDFPage,
        at centerPoint: CGPoint? = nil,
        undoManager: UndoManager?
    ) -> ImageLayerItem? {
        guard let doc = document else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound,
              let cgImg = explicitCGImage ?? PDFAnnotationEngine.fullResolutionCGImage(from: image) else { return nil }

        let pageBounds = page.bounds(for: .mediaBox)
        let w: CGFloat
        let h: CGFloat
        if let preferred = preferredPointSize, preferred.width > 4, preferred.height > 4 {
            let maxW = max(24.0, pageBounds.width - 16.0)
            let maxH = max(24.0, pageBounds.height - 16.0)
            let fitScale = min(1.0, min(maxW / preferred.width, maxH / preferred.height))
            w = max(24.0, preferred.width * fitScale)
            h = max(24.0, preferred.height * fitScale)
        } else {
            let imgSize = image.size.width > 0 && image.size.height > 0
                ? image.size
                : NSSize(width: CGFloat(cgImg.width), height: CGFloat(cgImg.height))
            let maxInitialW = min(max(120, pageBounds.width * 0.45), 360.0)
            let maxInitialH = min(max(100, pageBounds.height * 0.45), 320.0)
            let scale = min(1.0, min(maxInitialW / imgSize.width, maxInitialH / imgSize.height))
            w = max(24.0, imgSize.width * scale)
            h = max(24.0, imgSize.height * scale)
        }

        let targetCenter = centerPoint ?? CGPoint(x: pageBounds.midX, y: pageBounds.midY)
        let originX = min(max(pageBounds.minX + 8, targetCenter.x - w * 0.5), max(pageBounds.minX + 8, pageBounds.maxX - w - 8))
        let originY = min(max(pageBounds.minY + 8, targetCenter.y - h * 0.5), max(pageBounds.minY + 8, pageBounds.maxY - h - 8))
        let box = CGRect(x: originX, y: originY, width: w, height: h)

        let item = ImageLayerItem(
            id: UUID(),
            pageIndex: pageIndex,
            sourceHotspot: nil,
            baselineRect: .zero,
            rect: box,
            cgImage: cgImg,
            isVectorSource: false,
            isDeleted: false,
            isInserted: true
        )
        itemsByPage[pageIndex, default: []].append(item)
        selectedItemID = item.id
        selectedPageIndex = pageIndex

        registerInsertUndo(item: item, onPage: pageIndex, undoManager: undoManager)
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
        return item
    }

    /// Duplicates an existing figure in place on the same slide, cascaded by `(+18, -18)` pt.
    @discardableResult
    public func duplicateItem(
        id itemID: UUID,
        onPage pageIndex: Int,
        undoManager: UndoManager?
    ) -> ImageLayerItem? {
        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex),
              let source = item(id: itemID, onPage: pageIndex) else { return nil }

        let resolvedCG: CGImage?
        if let cg = source.cgImage {
            resolvedCG = cg
        } else if let spot = source.sourceHotspot,
                  let extracted = NativePDFExtractor.shared.extractImage(for: spot, on: page) {
            resolvedCG = PDFAnnotationEngine.fullResolutionCGImage(from: extracted)
        } else {
            resolvedCG = nil
        }
        guard let cgImg = resolvedCG else { return nil }

        let pageBounds = page.bounds(for: .mediaBox)
        let w = source.rect.width
        let h = source.rect.height
        let rawX = source.rect.minX + 18.0
        let rawY = source.rect.minY - 18.0
        let clampedX = min(max(pageBounds.minX + 4, rawX), max(pageBounds.minX + 4, pageBounds.maxX - w - 4))
        let clampedY = min(max(pageBounds.minY + 4, rawY), max(pageBounds.minY + 4, pageBounds.maxY - h - 4))
        let dupRect = CGRect(x: clampedX, y: clampedY, width: w, height: h)

        let dup = ImageLayerItem(
            id: UUID(),
            pageIndex: pageIndex,
            sourceHotspot: nil,
            baselineRect: .zero,
            rect: dupRect,
            cgImage: cgImg,
            isVectorSource: false,
            isDeleted: false,
            isInserted: true
        )
        itemsByPage[pageIndex, default: []].append(dup)
        selectedItemID = dup.id
        selectedPageIndex = pageIndex

        registerInsertUndo(item: dup, onPage: pageIndex, actionName: "Duplicate Figure", undoManager: undoManager)
        rebuildLivePage(at: pageIndex, didMutateDocument: true)
        return dup
    }

    /// Atomically transfers a figure from `sourcePageIndex` to `targetPageIndex` (used for cross-page dragging
    /// in Continuous Scroll mode) with single-step Undo/Redo across both pages.
    @discardableResult
    public func transferItem(
        id itemID: UUID,
        fromPage sourcePageIndex: Int,
        toPage targetPageIndex: Int,
        targetRect: CGRect,
        undoManager: UndoManager?
    ) -> ImageLayerItem? {
        guard sourcePageIndex != targetPageIndex,
              let doc = document,
              sourcePageIndex >= 0, sourcePageIndex < doc.pageCount,
              targetPageIndex >= 0, targetPageIndex < doc.pageCount,
              let srcPage = doc.page(at: sourcePageIndex),
              let dstPage = doc.page(at: targetPageIndex),
              var srcList = itemsByPage[sourcePageIndex],
              let srcIdx = srcList.firstIndex(where: { $0.id == itemID && !$0.isDeleted }) else {
            return nil
        }

        let originalItem = srcList[srcIdx]
        let resolvedCG: CGImage?
        if let cg = originalItem.cgImage {
            resolvedCG = cg
        } else if let spot = originalItem.sourceHotspot,
                  let extracted = NativePDFExtractor.shared.extractImage(for: spot, on: srcPage) {
            resolvedCG = PDFAnnotationEngine.fullResolutionCGImage(from: extracted)
        } else {
            resolvedCG = nil
        }
        guard let cgImg = resolvedCG else { return nil }

        let dstBounds = dstPage.bounds(for: .mediaBox)
        let fitScale = min(1.0, min(max(24.0, dstBounds.width - 16.0) / max(1.0, targetRect.width),
                                    max(24.0, dstBounds.height - 16.0) / max(1.0, targetRect.height)))
        let finalW = max(24.0, targetRect.width * fitScale)
        let finalH = max(24.0, targetRect.height * fitScale)
        let clampedX = min(max(dstBounds.minX + 4, targetRect.minX), max(dstBounds.minX + 4, dstBounds.maxX - finalW - 4))
        let clampedY = min(max(dstBounds.minY + 4, targetRect.minY), max(dstBounds.minY + 4, dstBounds.maxY - finalH - 4))
        let clampedDstRect = CGRect(x: clampedX, y: clampedY, width: finalW, height: finalH)

        // Mutate source page: delete baseline figure (or remove inserted item completely)
        var restoredSourceItem = originalItem
        restoredSourceItem.hiddenDuringDrag = false
        if originalItem.isInserted {
            srcList.remove(at: srcIdx)
            if srcList.isEmpty {
                itemsByPage.removeValue(forKey: sourcePageIndex)
            } else {
                itemsByPage[sourcePageIndex] = srcList
            }
        } else {
            srcList[srcIdx].isDeleted = true
            srcList[srcIdx].hiddenDuringDrag = false
            itemsByPage[sourcePageIndex] = srcList
        }

        // Insert onto destination page
        let transferred = ImageLayerItem(
            id: UUID(),
            pageIndex: targetPageIndex,
            sourceHotspot: nil,
            baselineRect: .zero,
            rect: clampedDstRect,
            cgImage: cgImg,
            isVectorSource: false,
            isDeleted: false,
            isInserted: true
        )
        itemsByPage[targetPageIndex, default: []].append(transferred)
        selectedItemID = transferred.id
        selectedPageIndex = targetPageIndex

        registerTransferUndo(
            originalItem: restoredSourceItem,
            sourcePageIndex: sourcePageIndex,
            transferredItem: transferred,
            targetPageIndex: targetPageIndex,
            undoManager: undoManager
        )

        rebuildLivePage(at: sourcePageIndex, didMutateDocument: true)
        rebuildLivePage(at: targetPageIndex, didMutateDocument: true)
        return transferred
    }

    private func registerTransferUndo(
        originalItem: ImageLayerItem,
        sourcePageIndex: Int,
        transferredItem: ImageLayerItem,
        targetPageIndex: Int,
        undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: "Move Figure to Page \(targetPageIndex + 1)") { um in
            um.registerUndo(withTarget: self) { store in
                // Remove transferred copy from target page
                var dstList = store.itemsByPage[targetPageIndex] ?? []
                dstList.removeAll { $0.id == transferredItem.id }
                if dstList.isEmpty {
                    store.itemsByPage.removeValue(forKey: targetPageIndex)
                } else {
                    store.itemsByPage[targetPageIndex] = dstList
                }
                // Restore original item on source page
                var srcList = store.itemsByPage[sourcePageIndex] ?? []
                if let idx = srcList.firstIndex(where: { $0.id == originalItem.id }) {
                    srcList[idx] = originalItem
                } else {
                    srcList.append(originalItem)
                }
                store.itemsByPage[sourcePageIndex] = srcList
                store.selectedItemID = originalItem.id
                store.selectedPageIndex = sourcePageIndex
                store.rebuildLivePage(at: targetPageIndex, didMutateDocument: true)
                store.rebuildLivePage(at: sourcePageIndex, didMutateDocument: true)

                um.registerUndo(withTarget: store) { redoStore in
                    redoStore.transferItem(
                        id: originalItem.id,
                        fromPage: sourcePageIndex,
                        toPage: targetPageIndex,
                        targetRect: transferredItem.rect,
                        undoManager: um
                    )
                }
            }
        }
    }

    // MARK: - Private Undo Helpers

    private func performUndoRegistration(_ undoManager: UndoManager, actionName: String?, _ body: (UndoManager) -> Void) {
        let needsGroup = !undoManager.groupsByEvent && undoManager.groupingLevel == 0
        if needsGroup { undoManager.beginUndoGrouping() }
        body(undoManager)
        if let actionName, !undoManager.isUndoing && !undoManager.isRedoing {
            undoManager.setActionName(actionName)
        }
        if needsGroup { undoManager.endUndoGrouping() }
    }

    private func registerRestoreUndo(for previousItem: ImageLayerItem, onPage pageIndex: Int, actionName: String, undoManager: UndoManager?) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: actionName) { um in
            um.registerUndo(withTarget: self) { store in
                var list = store.itemsByPage[pageIndex] ?? []
                if let idx = list.firstIndex(where: { $0.id == previousItem.id }) {
                    list[idx] = previousItem
                } else {
                    list.append(previousItem)
                }
                store.itemsByPage[pageIndex] = list
                store.selectedItemID = previousItem.id
                store.selectedPageIndex = pageIndex
                store.rebuildLivePage(at: pageIndex, didMutateDocument: true)

                um.registerUndo(withTarget: store) { redoStore in
                    guard let page = redoStore.document?.page(at: pageIndex) else { return }
                    redoStore.deleteItemOrHotspot(itemID: previousItem.id, on: page, undoManager: um)
                }
            }
        }
    }

    private func registerDeleteBaselineUndo(itemID: UUID, onPage pageIndex: Int, undoManager: UndoManager?) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: "Delete Figure from Slide") { um in
            um.registerUndo(withTarget: self) { store in
                guard var list = store.itemsByPage[pageIndex],
                      let idx = list.firstIndex(where: { $0.id == itemID }) else { return }
                let saved = list[idx]
                list.remove(at: idx)
                if list.isEmpty {
                    store.itemsByPage.removeValue(forKey: pageIndex)
                } else {
                    store.itemsByPage[pageIndex] = list
                }
                store.rebuildLivePage(at: pageIndex, didMutateDocument: true)

                um.registerUndo(withTarget: store) { redoStore in
                    guard let page = redoStore.document?.page(at: pageIndex) else { return }
                    redoStore.deleteItemOrHotspot(hotspot: saved.sourceHotspot, on: page, undoManager: um)
                }
            }
        }
    }

    private func registerInsertUndo(
        item: ImageLayerItem,
        onPage pageIndex: Int,
        actionName: String = "Insert Image",
        undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        performUndoRegistration(undoManager, actionName: actionName) { um in
            um.registerUndo(withTarget: self) { store in
                var list = store.itemsByPage[pageIndex] ?? []
                list.removeAll { $0.id == item.id }
                if list.isEmpty {
                    store.itemsByPage.removeValue(forKey: pageIndex)
                } else {
                    store.itemsByPage[pageIndex] = list
                }
                if store.selectedItemID == item.id {
                    store.clearSelection()
                }
                store.rebuildLivePage(at: pageIndex, didMutateDocument: true)

                um.registerUndo(withTarget: store) { redoStore in
                    redoStore.itemsByPage[pageIndex, default: []].append(item)
                    redoStore.selectedItemID = item.id
                    redoStore.selectedPageIndex = pageIndex
                    redoStore.registerInsertUndo(item: item, onPage: pageIndex, actionName: actionName, undoManager: um)
                    redoStore.rebuildLivePage(at: pageIndex, didMutateDocument: true)
                }
            }
        }
    }

    // MARK: - Edit Plan Building & Live Stream Rebuild (~2.4 ms on 286 MB PDF)

    /// Captures the edit plan for a single page (including `hiddenDuringDrag` / `hiddenDuringEdit` when building live previews).
    func editPlan(forPage pageIndex: Int, forDiskSave: Bool) -> PDFContentStreamEditor.PageEditPlan {
        Self.editPlan(
            from: itemsByPage[pageIndex] ?? [],
            textItems: textItemsByPage[pageIndex] ?? [],
            forDiskSave: forDiskSave
        )
    }

    nonisolated private static func editPlan(
        from items: [ImageLayerItem],
        textItems: [TextLayerItem],
        forDiskSave: Bool
    ) -> PDFContentStreamEditor.PageEditPlan {
        var plan = PDFContentStreamEditor.PageEditPlan()
        for item in items {
            if item.isDeleted || (!forDiskSave && item.hiddenDuringDrag && !item.isInserted) {
                if !item.isInserted {
                    plan.deletes.append(.init(
                        origRect: item.baselineRect,
                        imageName: item.sourceHotspot?.imageName,
                        sliceNames: item.sourceHotspot?.sliceNames,
                        sliceRects: item.sourceHotspot?.sliceRects,
                        pairedShadowNames: item.sourceHotspot?.pairedShadowNames,
                        pairedShadowRects: item.sourceHotspot?.pairedShadowRects,
                        drawIndex: item.sourceHotspot?.drawIndex,
                        formPath: item.sourceHotspot?.formPath,
                        isVectorGraphic: item.isVectorSource,
                        fallbackMaskColor: item.sampledBackgroundColor
                    ))
                }
                continue
            }

            if item.isInserted {
                if !forDiskSave && item.hiddenDuringDrag { continue }
                if let cg = item.cgImage {
                    plan.inserts.append(.init(
                        newRect: item.rect,
                        cgImage: cg,
                        layerPlacement: item.layerPlacement,
                        zOrder: item.zOrder
                    ))
                }
                continue
            }

            // Baseline image replaced with a transparent/processed custom bitmap
            if item.hasCustomImageReplacement, let cg = item.cgImage {
                plan.deletes.append(.init(
                    origRect: item.baselineRect,
                    imageName: item.sourceHotspot?.imageName,
                    sliceNames: item.sourceHotspot?.sliceNames,
                    sliceRects: item.sourceHotspot?.sliceRects,
                    pairedShadowNames: item.sourceHotspot?.pairedShadowNames,
                    pairedShadowRects: item.sourceHotspot?.pairedShadowRects,
                    drawIndex: item.sourceHotspot?.drawIndex,
                    formPath: item.sourceHotspot?.formPath,
                    isVectorGraphic: item.isVectorSource,
                    fallbackMaskColor: item.sampledBackgroundColor
                ))
                plan.inserts.append(.init(
                    newRect: item.rect,
                    cgImage: cg,
                    layerPlacement: item.layerPlacement,
                    zOrder: item.zOrder
                ))
                continue
            }

            // Moved, resized, or explicitly layered baseline figure
            if abs(item.rect.minX - item.baselineRect.minX) > 0.15
                || abs(item.rect.minY - item.baselineRect.minY) > 0.15
                || abs(item.rect.width - item.baselineRect.width) > 0.15
                || abs(item.rect.height - item.baselineRect.height) > 0.15
                || item.layerPlacement != .auto
                || item.zOrder != 0 {
                plan.moves.append(.init(
                    origRect: item.baselineRect,
                    newRect: item.rect,
                    imageName: item.sourceHotspot?.imageName,
                    sliceNames: item.sourceHotspot?.sliceNames,
                    sliceRects: item.sourceHotspot?.sliceRects,
                    pairedShadowNames: item.sourceHotspot?.pairedShadowNames,
                    pairedShadowRects: item.sourceHotspot?.pairedShadowRects,
                    drawIndex: item.sourceHotspot?.drawIndex,
                    formPath: item.sourceHotspot?.formPath,
                    isVectorGraphic: item.isVectorSource,
                    fallbackCGImage: item.cgImage,
                    fallbackMaskColor: item.sampledBackgroundColor,
                    layerPlacement: item.layerPlacement,
                    zOrder: item.zOrder
                ))
            }
        }

        for tItem in textItems {
            if forDiskSave && !tItem.isCommitted { continue }
            if tItem.isDeleted || (!forDiskSave && tItem.hiddenDuringEdit) {
                if tItem.baselineRect.width > 0.5 && tItem.baselineRect.height > 0.5 {
                    plan.textEdits.append(.init(
                        origRect: tItem.coversOriginal ? (tItem.coverRect ?? tItem.baselineRect) : tItem.baselineRect,
                        replacementRuns: [],
                        fallbackMaskColor: tItem.sampledBackgroundColor,
                        allowFallbackMask: true,
                        // A paragraph being typed into is hidden whole, all of its lines at once.
                        expectedLineCount: max(1, tItem.blockLines.count),
                        coversOriginal: tItem.coversOriginal
                    ))
                }
                continue
            }
            if tItem.isCommitted {
                // A whole paragraph is rewritten line by line, and only the lines that changed get
                // a request at all. A line with no request is never matched, so its text operators
                // are left exactly as the document had them — the point of editing a paragraph
                // without disturbing the rest of it.
                if tItem.coversOriginal {
                    plan.textEdits.append(.init(
                        origRect: tItem.coverRect ?? tItem.baselineRect,
                        replacementRuns: tItem.runs,
                        fallbackMaskColor: tItem.sampledBackgroundColor,
                        allowFallbackMask: true,
                        expectedLineCount: max(1, tItem.blockLines.count),
                        verifyBaseline: false,
                        coversOriginal: true
                    ))
                    continue
                }
                if !tItem.blockLines.isEmpty {
                    // The paragraph's own final line is deliberately short in justified text, so
                    // it is never stretched. A line the reflow emptied is not the final line of
                    // anything, so the last line that still has text is the one to spare.
                    let finalLine = tItem.blockLines.lastIndex { !$0.text.isEmpty }

                    for (index, line) in tItem.blockLines.enumerated()
                    where line.hasChanged
                        && line.originalRect.width > 0.5
                        && line.originalRect.height > 0.5 {
                        let justify = tItem.blockIsJustified
                            && tItem.blockMeasure > 0
                            && index != finalLine
                            && !line.text.isEmpty
                        plan.textEdits.append(.init(
                            origRect: line.originalRect,
                            replacementRuns: line.runs,
                            fallbackMaskColor: tItem.sampledBackgroundColor,
                            // A paragraph's lines are native text by construction, so the
                            // scanned-page mask must never appear for one of them.
                            allowFallbackMask: false,
                            justifyToMeasure: justify ? tItem.blockMeasure : nil,
                            verifyBaseline: !line.movedFromOriginal && !tItem.wasMoved
                        ))
                    }
                    continue
                }

                plan.textEdits.append(.init(
                    origRect: tItem.baselineRect,
                    replacementRuns: tItem.runs,
                    fallbackMaskColor: tItem.sampledBackgroundColor,
                    allowFallbackMask: true,
                    verifyBaseline: !tItem.wasMoved,
                    coversOriginal: tItem.coversOriginal,
                    allowsLeadingNewlineShift: tItem.attributedText.string.hasPrefix("\n")
                ))
            }
        }
        return plan
    }

    /// Captures all pending Image Layer & Text Layer edits that genuinely differ from disk.
    /// Read-only prewarmed baselines are NEVER included unless the page was actually mutated.
    func captureSavePlan(forFullRewrite: Bool = false) -> [Int: PDFContentStreamEditor.PageEditPlan] {
        let snap = saveSnapshotBox.snapshot()
        return Self.buildSavePlan(
            itemsByPage: snap.images,
            textItemsByPage: snap.texts,
            mutationRevisions: snap.mutationRevisions,
            savedRevisions: snap.savedRevisions,
            forFullRewrite: forFullRewrite
        ).editsByPage
    }

    /// Thread-safe source URL lookup for `PDFDocumentSaver.prepareWrite` across isolation domains.
    nonisolated static func sourceURL(for document: PDFDocument) -> URL? {
        saveSnapshotBox(for: document, createIfNeeded: false)?.currentSourceURL()
    }

    /// Returns `true` once any Image-Layer or Text-Layer edit on `document` has been saved to disk
    /// (meaning `sourceURL` on disk already reflects those content-stream edits).
    nonisolated static func hasSavedImageLayerEdits(for document: PDFDocument) -> Bool {
        saveSnapshotBox(for: document, createIfNeeded: false)?.hasSavedEdits() ?? false
    }

    /// Thread-safe static entry point for `PDFDocumentSaver.prepareWrite` across any concurrency isolation domain.
    nonisolated static func captureSavePlan(
        for document: PDFDocument,
        forFullRewrite: Bool
    ) -> CapturedSavePlan {
        guard let box = saveSnapshotBox(for: document, createIfNeeded: false) else {
            return CapturedSavePlan(editsByPage: [:], capturedRevisions: [:], activeEditedPages: [])
        }
        let snap = box.snapshot()
        return buildSavePlan(
            itemsByPage: snap.images,
            textItemsByPage: snap.texts,
            mutationRevisions: snap.mutationRevisions,
            savedRevisions: snap.savedRevisions,
            forFullRewrite: forFullRewrite
        )
    }

    /// Thread-safe static notification called by `PDFDocumentSaver.completeWrite` immediately after a disk swap succeeds.
    nonisolated static func markDiskSaveCompleted(
        for document: PDFDocument?,
        savedURL: URL,
        savedRevisions: [Int: Int],
        bakedPagesOnFullRewrite: Set<Int>?
    ) {
        guard let document, let box = saveSnapshotBox(for: document, createIfNeeded: false) else { return }
        box.markSaved(savedURL: savedURL, revisions: savedRevisions, bakedPagesOnFullRewrite: bakedPagesOnFullRewrite)
    }

    nonisolated private static func buildSavePlan(
        itemsByPage: [Int: [ImageLayerItem]],
        textItemsByPage: [Int: [TextLayerItem]],
        mutationRevisions: [Int: Int],
        savedRevisions: [Int: Int],
        forFullRewrite: Bool
    ) -> CapturedSavePlan {
        var candidatePages = Set(itemsByPage.keys)
        candidatePages.formUnion(textItemsByPage.keys)
        candidatePages.formUnion(mutationRevisions.keys)
        candidatePages.formUnion(savedRevisions.keys)

        var editsOut: [Int: PDFContentStreamEditor.PageEditPlan] = [:]
        var capturedRevs: [Int: Int] = [:]
        var activePages: Set<Int> = []

        for pageIndex in candidatePages.sorted() {
            let plan = editPlan(
                from: itemsByPage[pageIndex] ?? [],
                textItems: textItemsByPage[pageIndex] ?? [],
                forDiskSave: true
            )
            let mutRev = mutationRevisions[pageIndex] ?? 0
            let savedRev = savedRevisions[pageIndex] ?? 0

            if !plan.isEmpty {
                activePages.insert(pageIndex)
            }

            if forFullRewrite {
                // Full PDFDocument.write writes untouched base pages from memory: apply every page with active edits.
                if !plan.isEmpty {
                    editsOut[pageIndex] = plan
                    if mutRev > 0 { capturedRevs[pageIndex] = mutRev }
                } else if mutRev != savedRev {
                    // Page was previously edited and undone back to baseline; full rewrite already wrote clean base page.
                    capturedRevs[pageIndex] = mutRev
                }
            } else {
                // Incremental save: ONLY patch pages mutated since the last disk save!
                // Untouched prewarmed pages and previously-saved unchanged pages are completely skipped.
                guard mutRev != savedRev else { continue }
                if !plan.isEmpty {
                    editsOut[pageIndex] = plan
                    capturedRevs[pageIndex] = mutRev
                } else if savedRev > 0 {
                    // Page previously had edits written to disk and was undone back to baseline: restore baseline cleanly.
                    editsOut[pageIndex] = plan
                    capturedRevs[pageIndex] = mutRev
                } else {
                    // Edited and undone before ever hitting disk: nothing to write.
                    capturedRevs[pageIndex] = mutRev
                }
            }
        }
        return CapturedSavePlan(
            editsByPage: editsOut,
            capturedRevisions: capturedRevs,
            activeEditedPages: activePages
        )
    }

    private func applyPrebuiltLivePagePatch(
        _ prebuiltPatch: PDFContentStreamEditor.LivePreviewPatch?,
        at pageIndex: Int,
        didMutateDocument: Bool
    ) {
        if let prebuiltPatch,
           let baseData = ensureBaseData(),
           let doc = document,
           pageIndex >= 0, pageIndex < doc.pageCount,
           let page = doc.page(at: pageIndex) {
            if didMutateDocument {
                saveSnapshotBox.recordMutation(onPage: pageIndex)
            }
            let nextGen = (liveRebuildGenerationByPage[pageIndex] ?? 0) + 1
            liveRebuildGenerationByPage[pageIndex] = nextGen
            let reader = VirtualIncrementalPDFDataReader(base: baseData, tail: prebuiltPatch.tailData)
            if let patchedCGDoc = reader.makeCGPDFDocument(),
               let patchedCGPage = patchedCGDoc.page(at: pageIndex + 1) {
                let nextRev = (liveRevisionByPage[pageIndex] ?? 0) + 1
                liveRevisionByPage[pageIndex] = nextRev
                PDFImageLayerLivePageRegistry.shared.setLivePage(
                    cgDoc: patchedCGDoc,
                    cgPage: patchedCGPage,
                    for: page,
                    revision: nextRev
                )
            }
            NotificationCenter.default.post(
                name: .PDFImageLayerDidChange,
                object: doc,
                userInfo: [
                    "pageIndex": pageIndex,
                    "didMutateDocument": didMutateDocument
                ]
            )
            return
        }
        rebuildLivePage(at: pageIndex, didMutateDocument: didMutateDocument)
    }

    private func rebuildLivePage(at pageIndex: Int, didMutateDocument: Bool) {
        if didMutateDocument {
            saveSnapshotBox.recordMutation(onPage: pageIndex)
        }
        let nextGen = (liveRebuildGenerationByPage[pageIndex] ?? 0) + 1
        liveRebuildGenerationByPage[pageIndex] = nextGen

        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else { return }

        let plan = editPlan(forPage: pageIndex, forDiskSave: false)
        let needsBaselineRestoreOverBaseData = saveSnapshotBox.hasEditsInBaseData(onPage: pageIndex)

        if plan.isEmpty && !needsBaselineRestoreOverBaseData {
            PDFImageLayerLivePageRegistry.shared.clearLivePage(for: page)
        } else if let baseData = ensureBaseData(),
                  let previewPatch = PDFContentStreamEditor.buildLivePreviewPatch(
                      editsByPage: [pageIndex: plan],
                      againstBaseData: baseData,
                      baselineOwner: doc
                  ) {
            let reader = VirtualIncrementalPDFDataReader(base: baseData, tail: previewPatch.tailData)
            if let patchedCGDoc = reader.makeCGPDFDocument(),
               let patchedCGPage = patchedCGDoc.page(at: pageIndex + 1) {
                let nextRev = (liveRevisionByPage[pageIndex] ?? 0) + 1
                liveRevisionByPage[pageIndex] = nextRev
                PDFImageLayerLivePageRegistry.shared.setLivePage(
                    cgDoc: patchedCGDoc,
                    cgPage: patchedCGPage,
                    for: page,
                    revision: nextRev
                )
            } else {
                imageLayerLog.error("Failed to open patched CGPDFPage")
            }
        }

        NotificationCenter.default.post(
            name: .PDFImageLayerDidChange,
            object: doc,
            userInfo: [
                "pageIndex": pageIndex,
                "didMutateDocument": didMutateDocument
            ]
        )
    }

    private func scheduleAsyncLivePageRebuild(
        at pageIndex: Int,
        didMutateDocument: Bool,
        onLivePageApplied: (() -> Void)?
    ) {
        if didMutateDocument {
            saveSnapshotBox.recordMutation(onPage: pageIndex)
        }
        let nextGen = (liveRebuildGenerationByPage[pageIndex] ?? 0) + 1
        liveRebuildGenerationByPage[pageIndex] = nextGen

        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else {
            onLivePageApplied?()
            return
        }

        let plan = editPlan(forPage: pageIndex, forDiskSave: false)
        let needsBaselineRestoreOverBaseData = saveSnapshotBox.hasEditsInBaseData(onPage: pageIndex)

        if plan.isEmpty && !needsBaselineRestoreOverBaseData {
            PDFImageLayerLivePageRegistry.shared.clearLivePage(for: page)
            NotificationCenter.default.post(
                name: .PDFImageLayerDidChange,
                object: doc,
                userInfo: ["pageIndex": pageIndex, "didMutateDocument": didMutateDocument]
            )
            onLivePageApplied?()
            return
        }

        guard let baseData = ensureBaseData() else {
            onLivePageApplied?()
            return
        }
        let cacheHandle = PDFContentStreamEditor.documentCache(for: doc)
        let expectedDocID = ObjectIdentifier(doc)
        let expectedPageID = ObjectIdentifier(page)

        Self.livePreviewQueue.async { [weak self] in
            var builtDoc: CGPDFDocument? = nil
            var builtPage: CGPDFPage? = nil
            if let previewPatch = PDFContentStreamEditor.buildLivePreviewPatch(
                editsByPage: [pageIndex: plan],
                againstBaseData: baseData,
                baselineOwner: nil,
                cacheHandle: cacheHandle
            ) {
                let reader = VirtualIncrementalPDFDataReader(base: baseData, tail: previewPatch.tailData)
                if let cgDoc = reader.makeCGPDFDocument(),
                   let cgPage = cgDoc.page(at: pageIndex + 1) {
                    builtDoc = cgDoc
                    builtPage = cgPage
                }
            }

            DispatchQueue.main.async {
                // Superseded by a newer rebuild (an undo arriving mid-drag, say): the result is
                // stale and is not applied, but whoever was waiting on it — the drag sprite — is
                // still told, or it would stay pinned on screen.
                if let self, self.liveRebuildGenerationByPage[pageIndex] != nextGen {
                    onLivePageApplied?()
                    return
                }
                guard let self,
                      self.liveRebuildGenerationByPage[pageIndex] == nextGen,
                      let doc = self.document,
                      ObjectIdentifier(doc) == expectedDocID,
                      pageIndex < doc.pageCount,
                      let page = doc.page(at: pageIndex),
                      ObjectIdentifier(page) == expectedPageID else { return }

                if let builtDoc, let builtPage {
                    let nextRev = (self.liveRevisionByPage[pageIndex] ?? 0) + 1
                    self.liveRevisionByPage[pageIndex] = nextRev
                    PDFImageLayerLivePageRegistry.shared.setLivePage(
                        cgDoc: builtDoc,
                        cgPage: builtPage,
                        for: page,
                        revision: nextRev
                    )
                } else {
                    imageLayerLog.error("Failed to open patched CGPDFPage asynchronously")
                }

                onLivePageApplied?()
                NotificationCenter.default.post(
                    name: .PDFImageLayerDidChange,
                    object: doc,
                    userInfo: [
                        "pageIndex": pageIndex,
                        "didMutateDocument": didMutateDocument
                    ]
                )
            }
        }
    }
}
