//
//  PDFBackgroundDocument.swift
//  ExtractInteract
//
//  A background service owning private PDFDocument instances for everything that
//  should not block the main thread — without head-of-line blocking between user-initiated
//  work (hotspots, search, figure prewarm), sidebar thumbnails, and background prefetch/OCR.
//
//  PDFKit does not tolerate one PDFDocument being shared across threads. Each lane actor
//  owns its own private PDFDocument copy and runs one request at a time off the main thread.
//

import AppKit
import Foundation
import PDFKit
import os

// Copies of this lock share a single credential slot. A recycled cell or a
// cancelled task can retain its reader after the viewer has closed.
private typealias SessionPassword = OSAllocatedUnfairLock<String?>

// Each holder belongs exclusively to one lane. Access is synchronous so
// neither retirement nor a reset can interleave with a page/cache operation.
private nonisolated final class BackgroundDocumentHolder {
    private let url: URL
    private let password: SessionPassword
    private var document: PDFDocument?
    private(set) var encrypted = false
    private var didTryOpening = false
    private var retired = false

    init(url: URL, password: SessionPassword) {
        self.url = url
        self.password = password
    }

    func openedDocument() -> PDFDocument? {
        guard !retired else { return nil }
        if !didTryOpening {
            didTryOpening = true
            if let opened = PDFDocument(url: url) {
                encrypted = opened.isEncrypted
                if opened.isLocked {
                    _ = opened.unlock(withPassword: password.withLock { $0 } ?? "")
                }
                document = opened.isLocked ? nil : opened
            }
        }
        return document
    }

    func page(at index: Int) -> PDFPage? {
        guard let doc = openedDocument(), index >= 0, index < doc.pageCount else { return nil }
        return doc.page(at: index)
    }

    func retire() {
        retired = true
        document = nil
    }

    func reset() {
        document = nil
        didTryOpening = false
        encrypted = false
    }
}

private actor InteractiveDocumentLane {
    private let url: URL
    private let holder: BackgroundDocumentHolder
    private var figureCache: [Int: [Hotspot]] = [:]
    private var didLoadFigureCache = false
    private var retired = false
    private var loadedFileIdentity: String?
    private var unsavedFigurePages = 0
    private let cacheFolder: URL?

    init(url: URL, password: SessionPassword, cacheFolder: URL?) {
        self.url = url
        self.cacheFolder = cacheFolder
        self.holder = BackgroundDocumentHolder(url: url, password: password)
        self.loadedFileIdentity = PDFBackgroundDocument.diskIdentity(for: url)
    }

    // Authenticate the actual reader before returning even a cached empty page.
    // An owner-only PDF opens without a prompt but still requires memory-only storage.
    private func figureDocument() -> PDFDocument? {
        guard !retired, let identity = loadedFileIdentity,
              identity == PDFBackgroundDocument.diskIdentity(for: url) else { return nil }
        let doc = holder.openedDocument()
        guard !didLoadFigureCache else { return doc }
        guard identity == PDFBackgroundDocument.diskIdentity(for: url) else { return nil }
        didLoadFigureCache = true
        if holder.encrypted {
            PDFBackgroundDocument.discardLegacyScan(identity: identity, in: cacheFolder)
        } else if doc != nil, let cacheFolder,
                  let data = try? Data(contentsOf: PDFBackgroundDocument.scanFile(identity: identity, in: cacheFolder)),
                  let stored = try? JSONDecoder().decode([Int: [Hotspot]].self, from: data) {
            figureCache = stored
        }
        return doc
    }

    func saveFigureCache() {
        guard !retired, unsavedFigurePages > 0, !holder.encrypted, let cacheFolder,
              let identity = loadedFileIdentity, identity == PDFBackgroundDocument.diskIdentity(for: url),
              let data = try? JSONEncoder().encode(figureCache),
              identity == PDFBackgroundDocument.diskIdentity(for: url) else { return }
        let file = PDFBackgroundDocument.scanFile(identity: identity, in: cacheFolder)
        try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        if (try? data.write(to: file, options: .atomic)) != nil {
            unsavedFigurePages = 0
        }
    }

    func didSaveDocument(editedPages: Set<Int>, updatedImageHotspots: [Int: [Hotspot]],
                         stamp: PDFDocumentSaver.DiskStamp) {
        guard !retired, stamp == PDFDocumentSaver.DiskStamp(of: url) else { return }
        let wasEncrypted = holder.encrypted
        holder.reset()
        loadedFileIdentity = PDFBackgroundDocument.diskIdentity(for: url)
        unsavedFigurePages = 0
        guard let doc = figureDocument(), stamp == PDFDocumentSaver.DiskStamp(of: url),
              wasEncrypted == holder.encrypted else {
            // Never carry a previous revision's data across a protection change.
            figureCache.removeAll()
            return
        }
        for pageIdx in editedPages where (0..<doc.pageCount).contains(pageIdx) {
            figureCache[pageIdx] = updatedImageHotspots[pageIdx]
        }
        if !holder.encrypted, !figureCache.isEmpty || !editedPages.isEmpty {
            unsavedFigurePages = 1
            saveFigureCache()
        }
    }

    var pageCount: Int { holder.openedDocument()?.pageCount ?? 0 }

    func retire() {
        retired = true
        figureCache.removeAll()
        unsavedFigurePages = 0
        holder.retire()
    }

    func imageHotspots(pageIndex: Int) -> [Hotspot]? {
        guard !Task.isCancelled, let doc = figureDocument(),
              (0..<doc.pageCount).contains(pageIndex) else { return nil }
        if let cached = figureCache[pageIndex] { return cached }
        guard let page = doc.page(at: pageIndex), !Task.isCancelled else { return nil }
        let found = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: pageIndex)
        figureCache[pageIndex] = found
        if !holder.encrypted {
            unsavedFigurePages += 1
            if unsavedFigurePages >= 12 { saveFigureCache() }
        }
        return found
    }

    func textBlocks(pageIndex: Int) async -> [Hotspot]? {
        guard !Task.isCancelled, let page = holder.page(at: pageIndex) else { return nil }
        return autoreleasepool {
            NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: pageIndex)
        }
    }

    func extractFigureImages(
        requests: [(hotspot: Hotspot, forceRetinaCrop: Bool)],
        pageIndex: Int
    ) async -> [PDFBackgroundDocument.PrewarmedFigureResult] {
        guard !Task.isCancelled, !requests.isEmpty, let page = holder.page(at: pageIndex) else { return [] }
        return autoreleasepool {
            var results: [PDFBackgroundDocument.PrewarmedFigureResult] = []
            results.reserveCapacity(requests.count)
            for req in requests {
                if Task.isCancelled { break }
                let img: NSImage?
                if req.forceRetinaCrop {
                    img = NativePDFExtractor.shared.extractImage(for: req.hotspot, on: page, forceRetinaCrop: true)
                } else {
                    img = NativePDFExtractor.shared.extractImage(for: req.hotspot, on: page, forceRetinaCrop: false)
                        ?? NativePDFExtractor.shared.extractImage(for: req.hotspot, on: page, forceRetinaCrop: true)
                }
                guard let img,
                      let decodedCG = NativePDFExtractor.predecodedCGImage(from: img) else { continue }
                results.append(PDFBackgroundDocument.PrewarmedFigureResult(
                    hotspotID: req.hotspot.id,
                    forceRetinaCrop: req.forceRetinaCrop,
                    cgImage: decodedCG,
                    pointSize: img.size
                ))
            }
            return results
        }
    }
}

/// Geometry copied from the displayed page on the main actor. Neither the
/// PDFKit page nor its underlying CGPDFPage is part of the request.
nonisolated struct PDFPreviewRequest: Sendable {
    let index: Int
    let count: Int
    let box: PDFDisplayBox
    let bounds: CGRect
    let rotation: Int
    let transform: CGAffineTransform
    let displayRect: CGRect
    let pixelWidth: Int
    let pixelHeight: Int

    @MainActor init?(page: PDFPage, index: Int, count: Int, box: PDFDisplayBox) {
        guard (0..<count).contains(index) else { return nil }
        self.index = index
        self.count = count
        self.box = box
        bounds = page.bounds(for: box)
        rotation = page.rotation
        transform = page.transform(for: box)
        let rect = bounds.applying(transform).standardized
        guard [rect.width, rect.height, rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite),
              rect.width > 1, rect.height > 1 else { return nil }
        displayRect = rect
        let scale = min(2, 1024 / max(rect.width, rect.height))
        pixelWidth = max(4, Int((rect.width * scale).rounded()))
        pixelHeight = max(4, Int((rect.height * scale).rounded()))
    }

    @MainActor func matches(_ page: PDFPage, in document: PDFDocument, box: PDFDisplayBox) -> Bool {
        self.box == box && document.pageCount == count && document.page(at: index) === page &&
            page.rotation == rotation && page.bounds(for: box) == bounds && page.transform(for: box) == transform
    }

    func render(_ cgPage: CGPDFPage) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.scaleBy(
            x: CGFloat(pixelWidth) / displayRect.width,
            y: CGFloat(pixelHeight) / displayRect.height
        )
        ctx.translateBy(x: -displayRect.origin.x, y: -displayRect.origin.y)
        ctx.concatenate(transform)
        ctx.drawPDFPage(cgPage)
        return ctx.makeImage()
    }
}

/// Open, unlock and draw in a single actor turn. A reset or retirement
/// cannot interleave with a page access. Only images leave this lane.
private actor ThumbnailDocumentLane {
    private let url: URL
    private let password: SessionPassword
    private var stamp: PDFDocumentSaver.DiskStamp?
    private var document: PDFDocument?
    private var retired = false
    private var attempted = false

    init(url: URL, password: SessionPassword) {
        self.url = url
        self.password = password
        stamp = PDFDocumentSaver.DiskStamp(of: url)
    }

    func retire() {
        retired = true
        document = nil
    }

    func reset(to stamp: PDFDocumentSaver.DiskStamp?) {
        // Late notifications from an older save must not displace a newer reader.
        guard !retired, let stamp, PDFDocumentSaver.DiskStamp(of: url) == stamp else { return }
        document = nil
        attempted = false
        self.stamp = stamp
    }

    private func render(index: Int, draw: (PDFPage) -> CGImage?) -> CGImage? {
        guard !retired, !Task.isCancelled, index >= 0, let stamp,
              PDFDocumentSaver.DiskStamp(of: url) == stamp else { return nil }
        if !attempted {
            attempted = true
            guard let copy = PDFDocument(url: url),
                  !copy.isLocked || copy.unlock(withPassword: password.withLock { $0 } ?? ""),
                  PDFDocumentSaver.DiskStamp(of: url) == stamp else { return nil }
            document = copy
        }
        guard !Task.isCancelled, let document, index < document.pageCount,
              let page = document.page(at: index) else { return nil }
        let result = autoreleasepool { draw(page) }
        guard !Task.isCancelled, PDFDocumentSaver.DiskStamp(of: url) == stamp else { return nil }
        return result
    }

    func preview(_ request: PDFPreviewRequest) -> CGImage? {
        render(index: request.index) { page in
            guard page.document?.pageCount == request.count, page.bounds(for: request.box) == request.bounds,
                  let ref = page.pageRef else { return nil }
            return request.render(ref)
        }
    }

    func thumbnail(pageIndex: Int, maxDimension: CGFloat, rotation: Int?) -> CGImage? {
        guard maxDimension.isFinite, maxDimension > 0 else { return nil }
        return render(index: pageIndex) { page in
            // A sidebar cell can first appear after an unsaved rotation.
            // This synchronous block has sole access to the private page.
            let original = page.rotation
            if let rotation, rotation != original { page.rotation = rotation }
            defer { if page.rotation != original { page.rotation = original } }
            let bounds = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
            let aspect = bounds.width / max(1, bounds.height)
            let size = aspect > 1
                ? NSSize(width: maxDimension, height: max(10, maxDimension / aspect))
                : NSSize(width: max(10, maxDimension * aspect), height: maxDimension)
            return NativeFreeTextAnnotation.withOffscreenRendering {
                page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
        }
    }
}

private actor PrefetchDocumentLane {
    private let holder: BackgroundDocumentHolder

    init(url: URL, password: SessionPassword) {
        self.holder = BackgroundDocumentHolder(url: url, password: password)
    }

    func retire() { holder.retire() }

    func reset() { holder.reset() }

    func detectTableOfContents() async -> (pageCount: Int, items: [PDFTOCItem])? {
        guard !Task.isCancelled, let document = holder.openedDocument() else { return nil }
        return autoreleasepool {
            (document.pageCount, PDFOutlineEngine.shared.smartDetectTOC(in: document))
        }
    }

    func detectHandoutGrid() async -> HandoutDetectionResult? {
        guard !Task.isCancelled, let document = holder.openedDocument(), let source = document.documentRef else { return nil }
        return autoreleasepool {
            PDFSlideLayoutEngine.shared.detectHandoutGrid(in: source, pdfDoc: document)
        }
    }

    func renderForVisionOCR(pageIndex: Int, scale: CGFloat) async -> (cgImage: CGImage, nativeBlocks: [Hotspot])? {
        guard !Task.isCancelled, let page = holder.page(at: pageIndex) else { return nil }
        return autoreleasepool {
            guard let cgImage = NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: scale) else { return nil }
            let blocks = NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: pageIndex)
            return (cgImage, blocks)
        }
    }

    func annotatedPageIndices() async -> Set<Int>? {
        guard !Task.isCancelled,
              let document = holder.openedDocument(),
              let cgDoc = document.documentRef else { return nil }
        let count = cgDoc.numberOfPages
        var result = Set<Int>()
        for pageNum in 1...max(1, count) {
            guard pageNum <= count else { break }
            if Task.isCancelled { return nil }
            guard let cgPage = cgDoc.page(at: pageNum),
                  let dict = cgPage.dictionary else { continue }
            var annotsArray: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dict, "Annots", &annotsArray),
               let annotsArray,
               CGPDFArrayGetCount(annotsArray) > 0 {
                result.insert(pageNum - 1)
            }
        }
        return result
    }
}

private nonisolated final class SearchIndexBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _index: PDFSearchIndex?

    var current: PDFSearchIndex? {
        lock.lock()
        defer { lock.unlock() }
        return _index
    }

    func set(_ index: PDFSearchIndex?) {
        lock.lock()
        _index = index
        lock.unlock()
    }
}

private actor SearchDocumentLane {
    private let url: URL
    private let password: SessionPassword
    private let cacheFolder: URL?
    private let holder: BackgroundDocumentHolder
    private let indexBox: SearchIndexBox
    private var buildTask: Task<Void, Never>?
    private var percent = 0
    private var waiters: [UUID: AsyncStream<Int>.Continuation] = [:]
    private var generation = 0
    private var retired = false

    init(url: URL, password: SessionPassword, cacheFolder: URL?, indexBox: SearchIndexBox) {
        self.url = url
        self.password = password
        self.cacheFolder = cacheFolder
        self.holder = BackgroundDocumentHolder(url: url, password: password)
        self.indexBox = indexBox
    }

    /// Each request has its own cancellation point. A cancelled query can leave
    /// immediately even when another query or Find's prewarm still needs the build.
    func ensureSearchIndex(progress: (@MainActor @Sendable (Int) -> Void)? = nil) async -> PDFSearchIndex? {
        guard !retired, !Task.isCancelled else { return nil }
        if let existing = indexBox.current { return existing }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters[id] = continuation
        if waiters.count == 1 {
            percent = 0
            let targetURL = url, folder = cacheFolder, revision = generation
            let pwd = password.withLock { $0 }
            let draining = buildTask
            buildTask = Task(priority: .utility) {
                // Never multiply the worker pool during a rapid cancel and retry.
                await draining?.value
                guard !Task.isCancelled else { return }
                let built = await PDFSearchIndex.build(url: targetURL, password: pwd, cacheFolder: folder) { value in
                    await self.report(value, for: revision)
                }
                guard !Task.isCancelled, revision == generation else { return }
                buildTask = nil
                indexBox.set(built)
                finishWaiters()
            }
        }
        continuation.yield(percent)
        for await value in stream {
            if Task.isCancelled { break }
            await progress?(value)
        }
        if waiters.removeValue(forKey: id) != nil, waiters.isEmpty {
            generation &+= 1
            buildTask?.cancel()
        }
        return Task.isCancelled ? nil : indexBox.current
    }

    private func report(_ value: Int, for revision: Int) {
        guard revision == generation, value > percent else { return }
        percent = value
        for waiter in waiters.values { waiter.yield(value) }
    }

    private func finishWaiters() {
        for waiter in waiters.values { waiter.finish() }
        waiters.removeAll()
    }

    func retire() async {
        retired = true
        generation &+= 1
        let pending = buildTask
        pending?.cancel()
        buildTask = nil
        finishWaiters()
        indexBox.set(nil)
        holder.retire()
        await pending?.value
    }

    func invalidateAndRefresh(editedPages: Set<Int>) async {
        guard !retired else { return }
        generation &+= 1
        let revision = generation
        buildTask?.cancel()
        finishWaiters()
        let existing = indexBox.current
        indexBox.set(nil)
        holder.reset()
        guard let existing, !editedPages.isEmpty,
              let identity = PDFSearchIndex.diskIdentity(for: url),
              let doc = holder.openedDocument(), revision == generation,
              doc.isEncrypted == existing.isProtected, doc.pageCount == existing.pageCount else { return }
        var updated: [Int: String] = [:]
        for pageIdx in editedPages {
            guard (0..<doc.pageCount).contains(pageIdx), let page = doc.page(at: pageIdx) else { return }
            updated[pageIdx] = page.string ?? ""
        }
        guard PDFSearchIndex.diskIdentity(for: url) == identity else { return }
        let refreshed = existing.updating(pages: updated)
        indexBox.set(refreshed)
        if !doc.isEncrypted, let cacheFolder {
            let targetURL = url
            Task.detached(priority: .utility) {
                refreshed.saveToCache(url: targetURL, expectedIdentity: identity, cacheFolder: cacheFolder)
            }
        }
    }

    func normalizedRects(forPage pageIndex: Int, ranges: [NSRange]) async -> [CGRect] {
        guard !Task.isCancelled, !ranges.isEmpty,
              let page = holder.page(at: pageIndex) else { return [] }
        return autoreleasepool {
            let utf16Len = (page.string ?? "").utf16.count
            return ranges.map { r in
                guard r.location >= 0, r.length > 0, r.location + r.length <= utf16Len,
                      let sel = page.selection(for: r) else { return .zero }
                return PDFSearchEngine.normalizedRect(for: sel.bounds(for: page), on: page)
            }
        }
    }

    func healedExactMatches(
        forPage pageIndex: Int,
        query: String,
        existingBoxes: [CGRect],
        maxToAdd: Int
    ) async -> [PDFSearchMatch] {
        guard !Task.isCancelled, maxToAdd > 0,
              let page = holder.page(at: pageIndex) else { return [] }
        let matches = autoreleasepool {
            PDFSearchEngine.collectHealedExactMatchesOnPage(
                page: page,
                pageIndex: pageIndex,
                query: query,
                existingBoxes: existingBoxes,
                maxToAdd: maxToAdd
            )
        }
        return PDFSearchEngine.detachingSelections(matches)
    }

    func healedFuzzyMatches(
        forPage pageIndex: Int,
        query: String,
        queryTokens: [String],
        isMultiToken: Bool,
        existingBoxes: [CGRect],
        maxToAdd: Int
    ) async -> [PDFSearchMatch] {
        guard !Task.isCancelled, maxToAdd > 0,
              let page = holder.page(at: pageIndex) else { return [] }
        let matches = autoreleasepool {
            PDFSearchEngine.collectHealedFuzzyMatchesOnPage(
                page: page,
                pageIndex: pageIndex,
                query: query,
                queryTokens: queryTokens,
                isMultiToken: isMultiToken,
                existingBoxes: existingBoxes,
                maxToAdd: maxToAdd
            )
        }
        return PDFSearchEngine.detachingSelections(matches)
    }

    func fallbackSearch(
        query: String,
        pageHotspots: [Int: [Hotspot]],
        isFuzzy: Bool,
        rewritten: [Int: [PDFSearchEngine.RewrittenLine]]
    ) async -> [PDFSearchMatch] {
        guard !Task.isCancelled, let document = holder.openedDocument() else { return [] }
        let matches = PDFSearchEngine.shared.searchNow(
            query: query, document: document, pageHotspots: pageHotspots, isFuzzy: isFuzzy, rewritten: rewritten
        )
        return PDFSearchEngine.detachingSelections(matches)
    }
}

nonisolated final class PDFBackgroundDocument: @unchecked Sendable {
    // Don't allocate a full-document index for a short reading session in a large compilation.
    static func deferSearchUntilFind(pageCount: Int) -> Bool { pageCount >= 5_000 }

    /// The password the user entered for this file, kept so a replacement copy of the same file can be opened too.
    var password: String? { credential.withLock { $0 } }
    private let credential: SessionPassword

    private let interactiveLane: InteractiveDocumentLane
    let sourceURL: URL
    private let thumbnailLane: ThumbnailDocumentLane
    private let prefetchLane: PrefetchDocumentLane
    private let searchLane: SearchDocumentLane
    private let searchIndexBox = SearchIndexBox()

    /// - Parameter password: the password the user entered for this file, if it needed one.
    /// - Parameter cacheFolder: where figure-scan results are stored between sessions; nil turns that off.
    init(
        url: URL,
        password: String? = nil,
        cacheFolder: URL? = PDFBackgroundDocument.defaultCacheFolder,
        searchCacheFolder: URL? = PDFSearchIndex.defaultCacheFolder
    ) {
        let credential = SessionPassword(initialState: password)
        self.credential = credential
        self.interactiveLane = InteractiveDocumentLane(url: url, password: credential, cacheFolder: cacheFolder)
        self.sourceURL = url.standardizedFileURL
        self.thumbnailLane = ThumbnailDocumentLane(url: url, password: credential)
        self.prefetchLane = PrefetchDocumentLane(url: url, password: credential)
        self.searchLane = SearchDocumentLane(url: url, password: credential, cacheFolder: searchCacheFolder, indexBox: searchIndexBox)
    }

    // MARK: - Figure cache on disk

    static var defaultCacheFolder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ExtractInteract/FigureScans", isDirectory: true)
    }

    /// Bump when the figure detection rules change, so results found by older rules are not reused.
    static let figureCacheVersion = 7

    static func diskIdentity(for url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? Int64) ?? 0
        let file = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "v\(Self.figureCacheVersion)|\(url.standardizedFileURL.path)|\(modified)|\(size)|\(file)"
    }

    fileprivate static func scanFile(identity: String, in folder: URL) -> URL {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in identity.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return folder.appendingPathComponent("\(String(hash, radix: 16)).json")
    }

    /// Earlier builds cached protected figure geometry under the same v7 key.
    /// Remove only that revision's entry. unlink never recursively removes a directory.
    static func discardLegacyScan(identity: String, in folder: URL?) {
        guard let folder else { return }
        _ = unlink(scanFile(identity: identity, in: folder).path)
    }

    /// Writes figure results found since the last save. Only writes when the file on disk still matches
    /// the identity captured when these scan results were produced (never poisons a post-save file hash).
    func saveFigureCache() async {
        await interactiveLane.saveFigureCache()
    }

    /// Synchronizes all four background lanes after saving edits to disk so future hotspot scans,
    /// search, thumbnails, and `saveFigureCache()` never reuse stale pre-save locations.
    func didSaveDocument(editedPages: Set<Int>, updatedImageHotspots: [Int: [Hotspot]],
                         stamp: PDFDocumentSaver.DiskStamp? = nil) async {
        guard let current = PDFDocumentSaver.DiskStamp(of: sourceURL),
              stamp == nil || stamp == current else { return }
        async let resetThumb: Void = thumbnailLane.reset(to: current)
        async let resetPrefetch: Void = prefetchLane.reset()
        async let refreshSearch: Void = searchLane.invalidateAndRefresh(editedPages: editedPages)
        await interactiveLane.didSaveDocument(editedPages: editedPages, updatedImageHotspots: updatedImageHotspots,
                                              stamp: current)
        _ = await (resetThumb, resetPrefetch, refreshSearch)
    }

    var pageCount: Int {
        get async {
            await interactiveLane.pageCount
        }
    }

    // MARK: - Hotspots

    /// Figures on one page. Returns nil when the request was cancelled before it started or the page is unavailable.
    func imageHotspots(pageIndex: Int) async -> [Hotspot]? {
        await interactiveLane.imageHotspots(pageIndex: pageIndex)
    }

    /// Paragraph-level text blocks on one page. Returns nil when cancelled or unavailable.
    func textBlocks(pageIndex: Int) async -> [Hotspot]? {
        await interactiveLane.textBlocks(pageIndex: pageIndex)
    }

    // MARK: - Search (Dedicated Search Lane + Lock-Free Index Reads)

    /// A closed viewer owns all four readers. A stale task may retain this
    /// facade after close, but it must never cause another file open.
    func retire() async {
        credential.withLock { $0 = nil }
        async let search: Void = searchLane.retire()
        async let thumbnails: Void = thumbnailLane.retire()
        async let prefetch: Void = prefetchLane.retire()
        await interactiveLane.retire()
        _ = await (search, thumbnails, prefetch)
    }

    func prewarmSearchIndex(progress: (@MainActor @Sendable (Int) -> Void)? = nil) async {
        guard !Task.isCancelled else { return }
        _ = await searchLane.ensureSearchIndex(progress: progress)
    }

    /// Searches the whole document. Matches come back with character ranges instead of selections;
    /// re-attach them to the on-screen document with `PDFSearchEngine.attachingSelections`.
    func search(
        query: String,
        pageHotspots: [Int: [Hotspot]],
        isFuzzy: Bool,
        rewritten: [Int: [PDFSearchEngine.RewrittenLine]] = [:],
        progress: (@MainActor @Sendable (Int) -> Void)? = nil
    ) async -> [PDFSearchMatch] {
        let index: PDFSearchIndex?
        if let ready = searchIndexBox.current {
            index = ready
        } else {
            index = await searchLane.ensureSearchIndex(progress: progress)
        }
        guard !Task.isCancelled else { return [] }
        guard let index else {
            return await searchLane.fallbackSearch(
                query: query, pageHotspots: pageHotspots, isFuzzy: isFuzzy, rewritten: rewritten
            )
        }
        let lane = searchLane
        let callbacks = PDFSearchEngine.IndexedPageCallbacks(
            normalizedRects: { pageIdx, ranges in
                await lane.normalizedRects(forPage: pageIdx, ranges: ranges)
            },
            healedExact: { pageIdx, q, boxes, maxAdd in
                await lane.healedExactMatches(forPage: pageIdx, query: q, existingBoxes: boxes, maxToAdd: maxAdd)
            },
            healedFuzzy: { pageIdx, q, tokens, isMulti, boxes, maxAdd in
                await lane.healedFuzzyMatches(forPage: pageIdx, query: q, queryTokens: tokens, isMultiToken: isMulti, existingBoxes: boxes, maxToAdd: maxAdd)
            }
        )
        return await PDFSearchEngine.shared.searchIndexed(
            query: query,
            index: index,
            callbacks: callbacks,
            pageHotspots: pageHotspots,
            isFuzzy: isFuzzy,
            rewritten: rewritten
        )
    }

    func annotatedPageIndices() async -> Set<Int>? {
        await prefetchLane.annotatedPageIndices()
    }

    // MARK: - Table of contents (Prefetch Lane)

    /// Headings found by `PDFOutlineEngine.smartDetectTOC`, read from a dedicated prefetch copy so
    /// thumbnails and interactive queries never wait behind TOC scanning.
    func detectTableOfContents() async -> (pageCount: Int, items: [PDFTOCItem])? {
        await prefetchLane.detectTableOfContents()
    }

    // MARK: - Handouts (Prefetch Lane)

    /// Whether the document is an N-up handout (several slides per page), read from the prefetch lane.
    func detectHandoutGrid() async -> HandoutDetectionResult? {
        await prefetchLane.detectHandoutGrid()
    }

    // MARK: - Thumbnails (Thumbnail Lane)

    // Even a byte-identical clone has a new file identity. Retain the search
    // index for unchanged pages while rebinding both image readers.
    func resetPreviews(to stamp: PDFDocumentSaver.DiskStamp?) async {
        guard let stamp else { return }
        async let thumb: Void = thumbnailLane.reset(to: stamp)
        await interactiveLane.didSaveDocument(editedPages: [], updatedImageHotspots: [:], stamp: stamp)
        await thumb
    }

    func preview(_ request: PDFPreviewRequest) async -> CGImage? {
        await thumbnailLane.preview(request)
    }

    /// A thumbnail whose longest edge is `maxDimension` points. Returns nil when cancelled or unavailable.
    func thumbnail(pageIndex: Int, maxDimension: CGFloat = 440, rotation: Int? = nil) async -> CGImage? {
        await thumbnailLane.thumbnail(pageIndex: pageIndex, maxDimension: maxDimension, rotation: rotation)
    }

    // MARK: - Figure Pre-Warming (Interactive Lane, Off Main Thread)

    struct PrewarmedFigureResult: @unchecked Sendable {
        let hotspotID: UUID
        let forceRetinaCrop: Bool
        let cgImage: CGImage
        let pointSize: CGSize
    }

    /// Pre-extracts and decodes figure bitmaps on the interactive lane's isolated `PDFDocument` copy so
    /// `@MainActor` `mouseDown` hits cached uncompressed `CGImage` pixels immediately.
    func extractFigureImages(
        requests: [(hotspot: Hotspot, forceRetinaCrop: Bool)],
        pageIndex: Int
    ) async -> [PrewarmedFigureResult] {
        await interactiveLane.extractFigureImages(requests: requests, pageIndex: pageIndex)
    }

    // MARK: - Background Vision OCR Inputs (Prefetch Lane)

    /// Renders a page off the main thread for Vision OCR alongside native digital text blocks.
    func renderForVisionOCR(pageIndex: Int, scale: CGFloat = 3.0) async -> (cgImage: CGImage, nativeBlocks: [Hotspot])? {
        await prefetchLane.renderForVisionOCR(pageIndex: pageIndex, scale: scale)
    }
}
