//
//  PDFOCROrchestrator.swift
//  ExtractInteract
//
//  Orchestrates safe, chunked on-device OCR generation using Apple Vision.
//

import AppKit
import Foundation
import CoreGraphics
import CoreText
import CoreImage
import PDFKit
import Vision
import os

nonisolated private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFOCROrchestrator")

/// One line of text found on a page image, with its box in Vision's normalized coordinates
/// (0…1, origin at the bottom left of the image).
nonisolated struct OCRRecognizedLine: Sendable {
    let text: String
    let box: CGRect
}

/// Turns a page image into lines of text. The Vision recognizer in production; tests pass their own.
typealias OCRRecognizer = @Sendable (CGImage) throws -> [OCRRecognizedLine]

/// Counts the rendered page images alive at once, so tests can check that OCR memory stays bounded.
nonisolated final class OCRRenderedPageCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0
    private var peakValue = 0

    var peak: Int {
        lock.lock(); defer { lock.unlock() }
        return peakValue
    }

    fileprivate func began() {
        lock.lock(); defer { lock.unlock() }
        live += 1
        peakValue = max(peakValue, live)
    }

    fileprivate func ended() {
        lock.lock(); defer { lock.unlock() }
        live -= 1
    }
}

/// A rendered page image, in the page's display orientation. Held only for as long as it is being recognized.
nonisolated final class OCRRenderedPage: @unchecked Sendable {
    let index: Int
    let image: CGImage
    private let counter: OCRRenderedPageCounter?

    fileprivate init(index: Int, image: CGImage, counter: OCRRenderedPageCounter?) {
        self.index = index
        self.image = image
        self.counter = counter
        counter?.began()
    }

    deinit {
        counter?.ended()
    }
}

/// Owns the document being made searchable and the PDF being written. Being an actor, it touches
/// both from one thread at a time, so recognition of one page can run while the next is rendered.
private actor OCRDocumentWorker {
    private let document: PDFDocument
    private let context: CGContext
    private let counter: OCRRenderedPageCounter?
    private var isClosed = false

    init(sourceURL: URL, password: String? = nil, writingTo file: URL, counter: OCRRenderedPageCounter?) throws {
        guard let document = PDFDocument(url: sourceURL) else {
            throw PDFEngineError.unreadableDocument("Unable to load PDF document.")
        }
        if document.isLocked && !document.unlock(withPassword: password ?? "") {
            throw PDFEngineError.lockedDocument(sourceURL.lastPathComponent)
        }
        var defaultBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: file as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &defaultBox, nil) else {
            throw PDFEngineError.outputCreationFailed("Unable to create output PDF context.")
        }
        self.document = document
        self.context = context
        self.counter = counter
    }

    var pageCount: Int { document.pageCount }

    struct PreservedLink: Sendable {
        let sourcePageIndex: Int
        let displayBounds: CGRect
        let destinationPageIndex: Int?
        let destinationDisplayPoint: CGPoint?
        let url: URL?
    }

    /// The outline of the source, as items, to be put on the searchable copy.
    func outlineItems() -> [PDFTOCItem] {
        guard let root = document.outlineRoot else { return [] }
        var items: [PDFTOCItem] = []
        var lines: [String] = []
        PDFOutlineEngine.shared.traverseOutline(root, level: 0, doc: document, items: &items, mdLines: &lines)
        return items
    }

    /// Sendable snapshot of the source document's metadata attributes (Title, Author, Subject, Keywords, Creator).
    func documentMetadata() -> [(key: PDFDocumentAttribute, stringValue: String?, keywords: [String]?)] {
        guard let attrs = document.documentAttributes else { return [] }
        let keys: [PDFDocumentAttribute] = [.titleAttribute, .authorAttribute, .subjectAttribute, .creatorAttribute, .keywordsAttribute]
        var out: [(key: PDFDocumentAttribute, stringValue: String?, keywords: [String]?)] = []
        for k in keys {
            if k == .keywordsAttribute, let arr = attrs[k] as? [String], !arr.isEmpty {
                out.append((k, nil, arr))
            } else if let str = attrs[k] as? String, !str.isEmpty {
                out.append((k, str, nil))
            }
        }
        return out
    }

    /// Captures all internal GoTo and URI link annotations across the document in upright display coordinates.
    func preservedLinks() -> [PreservedLink] {
        var links: [PreservedLink] = []
        for pIdx in 0..<document.pageCount {
            guard let page = document.page(at: pIdx) else { continue }
            let toDisplay = page.transform(for: .mediaBox)
            for ann in page.annotations {
                let isLink = (ann.type == "Link") || ann.destination != nil || ann.url != nil || (ann.action is PDFActionGoTo) || (ann.action is PDFActionURL)
                guard isLink else { continue }
                let displayBounds = ann.bounds.applying(toDisplay).standardized
                guard !displayBounds.isEmpty else { continue }

                let url = ann.url ?? (ann.action as? PDFActionURL)?.url
                if let dest = ann.destination ?? (ann.action as? PDFActionGoTo)?.destination,
                   let targetPage = dest.page {
                    let targetIdx = document.index(for: targetPage)
                    guard targetIdx != NSNotFound else { continue }
                    var pt: CGPoint? = nil
                    if dest.point.x != kPDFDestinationUnspecifiedValue && dest.point.y != kPDFDestinationUnspecifiedValue {
                        pt = dest.point.applying(targetPage.transform(for: .mediaBox))
                    }
                    links.append(PreservedLink(
                        sourcePageIndex: pIdx,
                        displayBounds: displayBounds,
                        destinationPageIndex: targetIdx,
                        destinationDisplayPoint: pt,
                        url: url
                    ))
                } else if let url {
                    links.append(PreservedLink(
                        sourcePageIndex: pIdx,
                        displayBounds: displayBounds,
                        destinationPageIndex: nil,
                        destinationDisplayPoint: nil,
                        url: url
                    ))
                }
            }
        }
        return links
    }

    /// The page's media box as it is shown: turned by its rotation, with its origin moved to zero.
    /// This is the space `PDFPage.draw(with:to:)` draws in, and the space of the rendered image.
    private static func displaySize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .mediaBox)
        let quarterTurns = (((page.rotation % 360) + 360) % 360) / 90
        return quarterTurns % 2 == 1 ? CGSize(width: box.height, height: box.width) : box.size
    }

    func render(pageIndex: Int, scale: CGFloat, skipPureDigitalPages: Bool = false) throws -> OCRRenderedPage? {
        try Task.checkCancellation()
        let failure = PDFEngineError.outputCreationFailed("Page \(pageIndex + 1) could not be rendered safely for OCR.")
        guard let page = document.page(at: pageIndex) else { throw failure }
        if skipPureDigitalPages && !pageNeedsOCR(page) {
            return nil
        }
        return try autoreleasepool {
            let size = Self.displaySize(of: page)
            let w = (size.width * scale).rounded()
            let h = (size.height * scale).rounded()
            // Check in floating point before converting to Int or allocating a
            // bitmap. Limit one RGBA raster to 128 MiB before Vision scratch space.
            guard w.isFinite, h.isFinite, w >= 1, h >= 1, w <= 16_384, h <= 16_384,
                  w * h <= 33_554_432 else { throw failure }
            let width = Int(w)
            let height = Int(h)
            guard let bitmap = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { throw failure }
            bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            bitmap.scaleBy(x: scale, y: scale)
            NativeFreeTextAnnotation.withOffscreenRendering {
                page.draw(with: .mediaBox, to: bitmap)
            }
            guard let image = bitmap.makeImage() else { throw failure }
            return OCRRenderedPage(index: pageIndex, image: image, counter: counter)
        }
    }

    private func pageNeedsOCR(_ page: PDFPage) -> Bool {
        let cleanChars = (page.string ?? "").unicodeScalars.filter {
            $0.value != 0xFFFC && !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }.count
        if cleanChars >= 80, let pageRef = page.pageRef {
            // Pure digital page with no embedded raster images already has full searchable text.
            if PDFImageScanner().scan(pageRef: pageRef).isEmpty {
                return false
            }
        }
        return true
    }

    /// Draws the page into the output, upright and at the origin, with the recognized lines as invisible
    /// text over it. A line where the page already has selectable text is not added twice.
    func writePage(pageIndex: Int, lines: [OCRRecognizedLine]) {
        guard !isClosed, let page = document.page(at: pageIndex) else { return }
        autoreleasepool {
            let size = Self.displaySize(of: page)
            var mediaBox = CGRect(origin: .zero, size: size)
            context.beginPage(mediaBox: &mediaBox)
            context.saveGState()
            NativeFreeTextAnnotation.withOffscreenRendering {
                page.draw(with: .mediaBox, to: context)
            }
            context.restoreGState()

            // Display space back to the page's own coordinates, for the check against existing text.
            let toPage = page.transform(for: .mediaBox).inverted()
            context.setTextDrawingMode(.invisible)
            for line in lines {
                let target = CGRect(
                    x: line.box.origin.x * size.width,
                    y: line.box.origin.y * size.height,
                    width: line.box.width * size.width,
                    height: line.box.height * size.height
                )
                guard target.width > 0, target.height > 0 else { continue }

                if let existing = page.selection(for: target.applying(toPage))?.string {
                    let cleaned = existing.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { continue }
                }

                let fontSize = max(6.0, target.height * 0.85)
                let rawFont = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
                let rawLine = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: [
                    kCTFontAttributeName as NSAttributedString.Key: rawFont
                ]))
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                let naturalWidth = CTLineGetTypographicBounds(rawLine, &ascent, &descent, &leading)

                let rawScaleX = naturalWidth > 0 ? (target.width / naturalWidth) : 1.0
                let scaleX = min(4.0, max(0.25, rawScaleX))
                var matrix = CGAffineTransform(scaleX: scaleX, y: 1.0)
                let scaledFont = CTFontCreateCopyWithAttributes(rawFont, fontSize, &matrix, nil)
                let fitted = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: [
                    kCTFontAttributeName as NSAttributedString.Key: scaledFont
                ]))
                context.textPosition = CGPoint(x: target.minX, y: target.minY + descent)
                CTLineDraw(fitted, context)
            }
            context.endPage()
        }
    }

    /// Finishes the output file. Safe to call more than once.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        context.closePDF()
    }
}

/// Runs in the background: OCR opens its own copy of the file.
nonisolated final class PDFOCROrchestrator: Sendable {
    static let shared = PDFOCROrchestrator()

    /// Generates a searchable PDF with exact sub-pixel text coordinates using Apple Vision.
    ///
    /// The result is written next to `outputURL` and moved there only once it is complete and readable.
    /// If anything fails, whatever was at `outputURL` before is left exactly as it was.
    @concurrent
    func runChunkedOCR(
        sourceURL: URL,
        outputURL: URL,
        password: String? = nil,
        language: String = "eng",
        preferredEngine: PDFOCREngine = .visionEnhanced,
        onProgress: @Sendable @escaping (PDFBatchProgress) -> Void
    ) async throws -> PDFOCRResult {
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        let isEnhanced = (preferredEngine == .visionEnhanced)
        try await runNativeVisionSearchablePDF(
            sourceURL: sourceURL,
            outputURL: outputURL,
            password: password,
            language: language,
            enhanced: isEnhanced,
            onProgress: onProgress
        )
        return PDFOCRResult(outputURL: outputURL, engineUsed: preferredEngine)
    }

    // MARK: - Writing the result

    /// A new, empty folder on the same volume as `url`, for building a result that is then swapped in.
    private static func makeScratchFolder(for url: URL) throws -> URL {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
    }

    /// Moves a finished result into place in one step, after checking it opens with the expected page count.
    /// On failure `url` is left as it was.
    static func swapIntoPlace(_ file: URL, at url: URL, expectingPages pageCount: Int) throws {
        guard let check = PDFDocument(url: file), check.pageCount == pageCount else {
            throw PDFEngineError.outputCreationFailed("The searchable PDF came out unreadable, so nothing was saved.")
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: file)
        } else {
            try fileManager.moveItem(at: file, to: url)
        }
    }

    // MARK: - Vision

    private static func boxIoU(_ r1: CGRect, _ r2: CGRect) -> CGFloat {
        let inter = r1.intersection(r2)
        if inter.isNull || inter.isEmpty { return 0 }
        let area1 = r1.width * r1.height
        let area2 = r2.width * r2.height
        let union = area1 + area2 - (inter.width * inter.height)
        return union > 0 ? (inter.width * inter.height) / union : 0
    }

    private static func visionLanguages(for language: String) -> [String] {
        if language.starts(with: "hun") { return ["hu-HU", "en-US"] }
        if language.starts(with: "deu") { return ["de-DE", "en-US"] }
        if language.starts(with: "fra") { return ["fr-FR", "en-US"] }
        if language.starts(with: "spa") { return ["es-ES", "en-US"] }
        return ["en-US", "hu-HU", "de-DE", "fr-FR", "es-ES"]
    }

    /// Vision text recognition. The enhanced pass also reads a colour-flattened copy of the page, which
    /// finds text on coloured backgrounds the first pass misses.
    static func visionRecognizer(language: String, enhanced: Bool) -> OCRRecognizer {
        let languages = visionLanguages(for: language)
        let ciContext = HardwareProfile.sharedMetalCIContext

        let recognize: @Sendable (CGImage) throws -> (lines: [OCRRecognizedLine], avgConfidence: Float) = { image in
            var lines: [OCRRecognizedLine] = []
            var confidenceSum: Float = 0
            let request = VNRecognizeTextRequest { request, _ in
                for observation in request.results as? [VNRecognizedTextObservation] ?? [] {
                    guard let candidate = observation.topCandidates(1).first else { continue }
                    let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        lines.append(OCRRecognizedLine(text: text, box: observation.boundingBox))
                        confidenceSum += candidate.confidence
                    }
                }
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if #available(macOS 13.0, *) {
                request.automaticallyDetectsLanguage = true
            }
            request.recognitionLanguages = languages
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let avg = lines.isEmpty ? 0 : (confidenceSum / Float(lines.count))
            return (lines, avg)
        }

        return { image in
            let pass1 = try recognize(image)
            var lines = pass1.lines
            guard enhanced else { return lines }

            // Adaptive Pass 2: skip color-channel flattening on crisp monochrome scans where Pass 1 succeeded cleanly.
            let needsColorPass = lines.count < 8 || pass1.avgConfidence < 0.78 || AcceleratedImageOps.hasChromaticRegions(image)
            guard needsColorPass else { return lines }

            let ciImage = CIImage(cgImage: image)
            func channel(r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage? {
                guard let filter = CIFilter(name: "CIColorMatrix") else { return nil }
                filter.setValue(ciImage, forKey: kCIInputImageKey)
                filter.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputRVector")
                filter.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputGVector")
                filter.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputBVector")
                return filter.outputImage
            }
            guard let red = channel(r: 1, g: 0, b: 0),
                  let green = channel(r: 0, g: 1, b: 0),
                  let blue = channel(r: 0, g: 0, b: 1),
                  let blend1 = CIFilter(name: "CILightenBlendMode"),
                  let blend2 = CIFilter(name: "CILightenBlendMode") else { return lines }
            blend1.setValue(red, forKey: kCIInputImageKey)
            blend1.setValue(green, forKey: kCIInputBackgroundImageKey)
            blend2.setValue(blend1.outputImage, forKey: kCIInputImageKey)
            blend2.setValue(blue, forKey: kCIInputBackgroundImageKey)
            guard let output = blend2.outputImage,
                  let flattened = ciContext.createCGImage(output, from: output.extent) else { return lines }

            let pass2 = try recognize(flattened)
            for extra in pass2.lines where !lines.contains(where: { boxIoU($0.box, extra.box) > 0.35 }) {
                lines.append(extra)
            }
            return lines
        }
    }

    /// Native Apple Silicon Neural Engine Searchable PDF Generator with Enhanced Deep OCR.
    private func runNativeVisionSearchablePDF(
        sourceURL: URL,
        outputURL: URL,
        password: String? = nil,
        language: String,
        enhanced: Bool = true,
        onProgress: @Sendable @escaping (PDFBatchProgress) -> Void
    ) async throws {
        try await makeSearchablePDF(
            sourceURL: sourceURL,
            outputURL: outputURL,
            password: password,
            scale: enhanced ? 3.0 : 2.0,
            recognizer: Self.visionRecognizer(language: language, enhanced: enhanced),
            skipPureDigitalPages: true,
            maxConcurrentPages: HardwareProfile.current.ocrConcurrencyLimit,
            onProgress: onProgress
        )
    }

    /// Renders each page, recognizes its text and writes the page with an invisible text layer.
    ///
    /// The source is opened once, inside `OCRDocumentWorker`, and touched only there. When
    /// `maxConcurrentPages <= 1`, the next page is rendered while the current one is recognized,
    /// keeping peak rendered pages at <= 2. When `maxConcurrentPages > 1`, a bounded window of
    /// at most `maxConcurrentPages` recognition tasks runs concurrently on ANE/GPU while pages
    /// are written back in strict document order.
    ///
    /// - Parameter counter: records how many rendered pages were alive at once (tests only).
    func makeSearchablePDF(
        sourceURL: URL,
        outputURL: URL,
        password: String? = nil,
        scale: CGFloat,
        recognizer: @escaping OCRRecognizer,
        counter: OCRRenderedPageCounter? = nil,
        skipPureDigitalPages: Bool = false,
        maxConcurrentPages: Int = 1,
        onProgress: @Sendable @escaping (PDFBatchProgress) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard !PDFDocumentSaver.sameFile(sourceURL, outputURL) else {
            throw PDFEngineError.outputCreationFailed("Choose a different file for the searchable copy.")
        }
        let scratchFolder = try Self.makeScratchFolder(for: outputURL)
        defer { try? FileManager.default.removeItem(at: scratchFolder) }
        let scratchFile = scratchFolder.appendingPathComponent(outputURL.lastPathComponent)

        let worker = try OCRDocumentWorker(sourceURL: sourceURL, password: password, writingTo: scratchFile, counter: counter)
        let totalPages = await worker.pageCount
        guard totalPages > 0 else {
            await worker.close()
            throw PDFEngineError.unreadableDocument("Document contains 0 pages.")
        }

        onProgress(PDFBatchProgress(
            currentPage: 0,
            totalPages: totalPages,
            currentBatch: 0,
            totalBatches: totalPages,
            statusMessage: "Initializing Apple Silicon Neural Engine OCR..."
        ))

        if maxConcurrentPages <= 1 {
            var nextRender: Task<OCRRenderedPage?, Error>? = Task { try await worker.render(pageIndex: 0, scale: scale, skipPureDigitalPages: skipPureDigitalPages) }
            do {
                for index in 0..<totalPages {
                    try Task.checkCancellation()
                    var rendered = try await nextRender?.value
                    nextRender = index + 1 < totalPages
                        ? Task { try await worker.render(pageIndex: index + 1, scale: scale, skipPureDigitalPages: skipPureDigitalPages) }
                        : nil
                    try Task.checkCancellation()

                    let lines = try rendered.map { try recognizer($0.image) } ?? []
                    rendered = nil // the page image is not needed past recognition
                    await worker.writePage(pageIndex: index, lines: lines)

                    let done = index + 1
                    onProgress(PDFBatchProgress(
                        currentPage: done,
                        totalPages: totalPages,
                        currentBatch: done,
                        totalBatches: totalPages,
                        statusMessage: "Page \(done)/\(totalPages) (\(Int(Double(done) / Double(totalPages) * 100))%) • Neural Engine"
                    ))
                }
            } catch {
                nextRender?.cancel()
                _ = try? await nextRender?.value
                await worker.close()
                throw error
            }
        } else {
            let windowLimit = min(maxConcurrentPages, totalPages, 4)
            do {
                try await withThrowingTaskGroup(of: (Int, [OCRRecognizedLine]).self) { group in
                    var nextToRender = 0
                    var nextToWrite = 0
                    var completedResults: [Int: [OCRRecognizedLine]] = [:]

                    func enqueueNextIfAvailable() async throws {
                        guard nextToRender < totalPages, nextToRender - nextToWrite < windowLimit else { return }
                        try Task.checkCancellation()
                        let pageIdx = nextToRender
                        nextToRender += 1
                        let renderedPage = try await worker.render(
                            pageIndex: pageIdx,
                            scale: scale,
                            skipPureDigitalPages: skipPureDigitalPages
                        )
                        try Task.checkCancellation()
                        group.addTask {
                            var retained = renderedPage
                            let lines = try retained.map { try recognizer($0.image) } ?? []
                            retained = nil
                            return (pageIdx, lines)
                        }
                    }

                    for _ in 0..<windowLimit {
                        try await enqueueNextIfAvailable()
                    }

                    while let (doneIndex, lines) = try await group.next() {
                        completedResults[doneIndex] = lines
                        try Task.checkCancellation()

                        while let readyLines = completedResults.removeValue(forKey: nextToWrite) {
                            await worker.writePage(pageIndex: nextToWrite, lines: readyLines)
                            nextToWrite += 1
                            let done = nextToWrite
                            onProgress(PDFBatchProgress(
                                currentPage: done,
                                totalPages: totalPages,
                                currentBatch: done,
                                totalBatches: totalPages,
                                statusMessage: "Page \(done)/\(totalPages) (\(Int(Double(done) / Double(totalPages) * 100))%) • Neural Engine"
                            ))
                        }

                        // Count queued results as well as tasks. A slow first page
                        // must not retain the remaining document's OCR in memory.
                        while nextToRender < totalPages && nextToRender - nextToWrite < windowLimit {
                            try await enqueueNextIfAvailable()
                        }
                    }

                    while let readyLines = completedResults.removeValue(forKey: nextToWrite) {
                        await worker.writePage(pageIndex: nextToWrite, lines: readyLines)
                        nextToWrite += 1
                    }
                }
            } catch {
                await worker.close()
                throw error
            }
        }
        await worker.close()
        try Task.checkCancellation()
        let outlineItems = await worker.outlineItems()
        let metadata = await worker.documentMetadata()
        let links = await worker.preservedLinks()

        // Bookmarks, document metadata, and clickable links from the original go onto the searchable
        // copy, which is then saved atomically.
        if outlineItems.isEmpty && metadata.isEmpty && links.isEmpty {
            try Task.checkCancellation()
            try Self.swapIntoPlace(scratchFile, at: outputURL, expectingPages: totalPages)
        } else {
            guard let result = PDFDocument(url: scratchFile), result.pageCount == totalPages else {
                throw PDFEngineError.outputCreationFailed("The searchable PDF came out unreadable, so nothing was saved.")
            }
            if !metadata.isEmpty {
                var attrs = result.documentAttributes ?? [:]
                for item in metadata {
                    if let kw = item.keywords {
                        attrs[item.key] = kw
                    } else if let str = item.stringValue {
                        attrs[item.key] = str
                    }
                }
                result.documentAttributes = attrs
            }
            for link in links {
                guard let srcPage = result.page(at: link.sourcePageIndex) else { continue }
                let ann = PDFAnnotation(bounds: link.displayBounds, forType: .link, withProperties: nil)
                ann.userName = "" // Avoid PDFKit’s default account name on rebuilt links.
                let border = PDFBorder()
                border.lineWidth = 0
                ann.border = border
                if let destIdx = link.destinationPageIndex,
                   let targetPage = result.page(at: destIdx) {
                    let pt = link.destinationDisplayPoint
                        ?? CGPoint(x: kPDFDestinationUnspecifiedValue, y: kPDFDestinationUnspecifiedValue)
                    let dest = PDFDestination(page: targetPage, at: pt)
                    ann.destination = dest
                    ann.action = PDFActionGoTo(destination: dest)
                } else if let url = link.url {
                    ann.url = url
                    ann.action = PDFActionURL(url: url)
                }
                srcPage.addAnnotation(ann)
            }
            if !outlineItems.isEmpty {
                _ = PDFOutlineEngine.shared.embedTOC(in: result, items: outlineItems)
            }
            try Task.checkCancellation()
            try PDFDocumentSaver.write(result, to: outputURL)
        }

        onProgress(PDFBatchProgress(
            currentPage: totalPages,
            totalPages: totalPages,
            currentBatch: totalPages,
            totalBatches: totalPages,
            statusMessage: "✓ Complete! Searchable PDF ready."
        ))
    }
}
