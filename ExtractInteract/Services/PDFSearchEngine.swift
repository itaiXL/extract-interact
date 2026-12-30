//
//  PDFSearchEngine.swift
//  ExtractInteract
//
//  High-performance dual-layer search engine for PDF documents.
//  Performs blazing-fast exact and intelligent fuzzy search across both
//  native vector text layers (PDFKit) and Vision OCR / figure text layers.
//

import Foundation
import CoreGraphics
import PDFKit

nonisolated public enum SearchMatchLayer: String, Equatable, Sendable {
    case digitalText = "Digital Text"
    case figureOCR = "Figure OCR"
}

nonisolated public struct PDFSearchMatch: Identifiable, Equatable, @unchecked Sendable {
    public let id: UUID
    public let pageIndex: Int
    public let layer: SearchMatchLayer
    public let matchedText: String
    public let snippet: String
    /// The matched text as a selection. It belongs to the document that was searched, so it is only
    /// usable with that document; see `textRange` for carrying a match over to another copy.
    public var selection: PDFSelection?
    /// Character range of the match on its page, valid for any copy of the same file.
    public var textRange: NSRange?
    /// All character ranges when a healed match spans multiple split PDFKit line fragments.
    public var textRanges: [NSRange]?
    public let hotspotId: UUID?
    public let normalizedRect: CGRect?
    /// Media-box PDF rect for rewritten text blocks / annotations that have no stale `PDFSelection`.
    public let matchRect: CGRect?
    public let isExact: Bool
    
    public init(
        id: UUID = UUID(),
        pageIndex: Int,
        layer: SearchMatchLayer,
        matchedText: String,
        snippet: String,
        selection: PDFSelection? = nil,
        textRange: NSRange? = nil,
        textRanges: [NSRange]? = nil,
        hotspotId: UUID? = nil,
        normalizedRect: CGRect? = nil,
        matchRect: CGRect? = nil,
        isExact: Bool = true
    ) {
        self.textRange = textRange
        self.textRanges = textRanges
        self.id = id
        self.pageIndex = pageIndex
        self.layer = layer
        self.matchedText = matchedText
        self.snippet = snippet
        self.selection = selection
        self.hotspotId = hotspotId
        self.normalizedRect = normalizedRect
        self.matchRect = matchRect
        self.isExact = isExact
    }
    
    public static func == (lhs: PDFSearchMatch, rhs: PDFSearchMatch) -> Bool {
        lhs.id == rhs.id
    }
}

nonisolated public final class PDFSearchEngine: @unchecked Sendable {
    public static let shared = PDFSearchEngine()
    private init() {}
    
    // MARK: - Normalization & String Helpers
    
    public static func normalize(_ str: String) -> String {
        return str.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// Computes Levenshtein edit distance between two strings with early exit optimization.
    public static func levenshteinDistance(_ s1: String, _ s2: String) -> Int {
        let a = Array(s1.lowercased())
        let b = Array(s2.lowercased())
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        if a == b { return 0 }
        
        var prev = [Int](0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = curr
        }
        return prev[n]
    }
    
    /// Checks if a candidate word matches a search query using typo-tolerant fuzzy metrics.
    public static func isFuzzyMatch(candidate: String, query: String) -> Bool {
        let cNorm = normalize(candidate)
        let qNorm = normalize(query)
        return isFuzzyMatchNormalized(candidateNorm: cNorm, queryNorm: qNorm, queryChars: Array(qNorm))
    }

    /// Fast pre-normalized variant of `isFuzzyMatch(candidate:query:)` with O(1) length guard
    /// and early-exit banded Levenshtein check.
    public static func isFuzzyMatchNormalized(
        candidateNorm cNorm: String,
        queryNorm qNorm: String,
        queryChars qChars: [Character]
    ) -> Bool {
        if cNorm.isEmpty || qNorm.isEmpty { return false }
        if cNorm == qNorm { return true }

        let qLen = qChars.count
        if qLen >= 4 {
            if cNorm.hasPrefix(qNorm) || cNorm.contains(qNorm) {
                return true
            }
        } else {
            return cNorm.hasPrefix(qNorm)
        }

        let maxDist = qLen <= 6 ? 1 : 2
        let cChars = Array(cNorm)
        let cLen = cChars.count
        guard abs(cLen - qLen) <= maxDist else { return false }
        if cChars == qChars { return true }

        var prev = [Int](0...qLen)
        var curr = [Int](repeating: 0, count: qLen + 1)
        for i in 1...cLen {
            curr[0] = i
            var rowMin = i
            let ci = cChars[i - 1]
            for j in 1...qLen {
                let cost = (ci == qChars[j - 1]) ? 0 : 1
                let v = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                curr[j] = v
                if v < rowMin { rowMin = v }
            }
            if rowMin > maxDist { return false }
            swap(&prev, &curr)
        }
        return prev[qLen] <= maxDist
    }
    
    // MARK: - Snippet & Selection Extraction Helpers

    /// Extracts a context window centered strictly on `matchRange` inside `rawText`,
    /// ensuring multiple occurrences on the same page yield distinct snippets.
    public static func makeSnippet(in rawText: String, matchRange: NSRange) -> String {
        let nsStr = rawText as NSString
        guard nsStr.length > 0 else { return "" }
        let safeLoc = max(0, min(matchRange.location, nsStr.length))
        let safeLen = max(0, min(matchRange.length, nsStr.length - safeLoc))
        let rawStart = max(0, safeLoc - 48)
        let rawEnd = min(nsStr.length, safeLoc + safeLen + 62)
        let safeRange = nsStr.rangeOfComposedCharacterSequences(
            for: NSRange(location: rawStart, length: max(0, rawEnd - rawStart))
        )
        let sub = nsStr.substring(with: safeRange)
        var cleaned = collapseSnippetWhitespace(sub)
        if safeRange.location > 0 { cleaned = "…" + cleaned }
        if safeRange.location + safeRange.length < nsStr.length { cleaned += "…" }
        return cleaned.isEmpty ? nsStr.substring(with: NSRange(location: safeLoc, length: safeLen)) : cleaned
    }

    private static func collapseSnippetWhitespace(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var inSpace = false
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !inSpace && !out.isEmpty {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                inSpace = false
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }
    
    /// Resolves an exact PDFSelection for a word, correcting for character drift
    /// caused by ligatures, soft hyphens, or font encoding variations.
    public static func preciseSelection(for range: NSRange, word: String, on page: PDFPage) -> PDFSelection? {
        if let sel = page.selection(for: range) {
            let selStr = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if selStr.compare(word, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                return sel
            }
        }
        
        // Drift correction: probe immediate neighborhood (+/- 4 characters)
        let nsString = (page.string ?? "") as NSString
        guard nsString.length > 0 else { return page.selection(for: range) }
        
        for offset in [-1, 1, -2, 2, -3, 3, -4, 4] {
            let newLoc = range.location + offset
            if newLoc >= 0 && newLoc + range.length <= nsString.length {
                let candidateRange = NSRange(location: newLoc, length: range.length)
                if let candidateSel = page.selection(for: candidateRange) {
                    let candidateStr = candidateSel.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if candidateStr.compare(word, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                        return candidateSel
                    }
                }
            }
        }
        
        return page.selection(for: range)
    }

    /// Extracts a high-quality, readable sentence or line context snippet for quick identification in the UI.
    public static func makeSentenceSnippet(from selection: PDFSelection, query: String) -> String {
        guard let snippetSel = selection.copy() as? PDFSelection else {
            return selection.string ?? query
        }
        snippetSel.extendForLineBoundaries()
        var text = snippetSel.string ?? ""
        if text.count < 50 {
            snippetSel.extend(atStart: 35)
            snippetSel.extend(atEnd: 45)
            text = snippetSel.string ?? ""
        }
        
        // Normalize line breaks & tabs into clean single spaces
        let cleaned = text
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return selection.string ?? query
        }
        
        if cleaned.count <= 140 {
            return cleaned
        }
        
        let nsStr = cleaned as NSString
        var matchRange = nsStr.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        
        // Fallback: If full query is not found as a verbatim substring (e.g. fuzzy/multi-word spacing),
        // find the first matching query token
        if matchRange.location == NSNotFound {
            let tokens = query.components(separatedBy: .whitespacesAndNewlines).filter { $0.count >= 2 }
            for tok in tokens {
                let r = nsStr.range(of: tok, options: [.caseInsensitive, .diacriticInsensitive])
                if r.location != NSNotFound {
                    matchRange = r
                    break
                }
            }
        }
        
        if matchRange.location != NSNotFound {
            let start = max(0, matchRange.location - 45)
            let end = min(nsStr.length, matchRange.location + matchRange.length + 55)
            let sub = nsStr.substring(with: NSRange(location: start, length: end - start))
            var res = sub.trimmingCharacters(in: .whitespacesAndNewlines)
            if start > 0 { res = "…" + res }
            if end < nsStr.length { res = res + "…" }
            return res
        }
        
        return String(cleaned.prefix(130)) + "…"
    }
    
    /// Cleans and formats OCR bounding box text for clear snippet presentation.
    public static func cleanOCRSnippet(text: String, query: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return query }
        if cleaned.count <= 140 { return cleaned }
        
        let nsStr = cleaned as NSString
        var matchRange = nsStr.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        if matchRange.location == NSNotFound {
            let tokens = query.components(separatedBy: .whitespacesAndNewlines).filter { $0.count >= 2 }
            for tok in tokens {
                let r = nsStr.range(of: tok, options: [.caseInsensitive, .diacriticInsensitive])
                if r.location != NSNotFound {
                    matchRange = r
                    break
                }
            }
        }
        
        if matchRange.location != NSNotFound {
            let start = max(0, matchRange.location - 45)
            let end = min(nsStr.length, matchRange.location + matchRange.length + 55)
            let sub = nsStr.substring(with: NSRange(location: start, length: end - start))
            var res = sub.trimmingCharacters(in: .whitespacesAndNewlines)
            if start > 0 { res = "…" + res }
            if end < nsStr.length { res = res + "…" }
            return res
        }
        return String(cleaned.prefix(130)) + "…"
    }
    
    // MARK: - Search Execution
    
    /// Performs asynchronous dual-layer search across both native PDF text and OCR figure layers.
    /// Runs offloaded from the main thread at .userInitiated priority to maintain 120 FPS UI scrolling.
    /// A line an edit has rewritten: what it says now, where that sits, and what it replaced.
    public struct RewrittenLine: Sendable {
        public let text: String
        /// Where the new text sits, in PDF page points.
        public let rect: CGRect
        /// The rect of the text it replaced, which the page's own stream still holds.
        public let replacedRect: CGRect
        /// Precomputed normalized rect of `rect` in mediaBox space.
        public let normalizedRect: CGRect
        /// Precomputed normalized rect of `replacedRect` in mediaBox space.
        public let replacedNormalizedRect: CGRect

        public init(
            text: String,
            rect: CGRect,
            replacedRect: CGRect,
            normalizedRect: CGRect = .zero,
            replacedNormalizedRect: CGRect = .zero
        ) {
            self.text = text
            self.rect = rect
            self.replacedRect = replacedRect
            self.normalizedRect = normalizedRect
            self.replacedNormalizedRect = replacedNormalizedRect
        }
    }

    /// The lines an edit has rewritten, by page.
    ///
    /// An edit is held by the store until the file is saved: the page's own stream still carries
    /// the words that were replaced, and PDFKit's text layer still describes the page as it was
    /// opened. Neither knows what the reader typed. This is the only place that does, so search
    /// asks it — on the main actor, where the store lives.
    @MainActor
    static func rewrittenLines(
        in document: PDFDocument,
        candidateAnnotationPages: Set<Int>? = nil
    ) -> [Int: [RewrittenLine]] {
        let store = PDFImageLayerStore.store(for: document)
        let targetPages: [Int]
        if let candidateAnnotationPages {
            var set = candidateAnnotationPages
            if let edited = store?.editedPageIndices {
                set.formUnion(edited)
            }
            targetPages = set.filter { $0 >= 0 && $0 < document.pageCount }.sorted()
        } else if document.pageCount > 60, let cgDoc = document.documentRef {
            var set = store?.editedPageIndices ?? []
            let count = cgDoc.numberOfPages
            for pageNum in 1...max(1, count) {
                guard pageNum <= count else { break }
                if let cgPage = cgDoc.page(at: pageNum),
                   let dict = cgPage.dictionary {
                    var annots: CGPDFArrayRef?
                    if CGPDFDictionaryGetArray(dict, "Annots", &annots),
                       let annots,
                       CGPDFArrayGetCount(annots) > 0 {
                        set.insert(pageNum - 1)
                    }
                }
            }
            targetPages = set.filter { $0 >= 0 && $0 < document.pageCount }.sorted()
        } else {
            targetPages = Array(0..<document.pageCount)
        }

        var byPage: [Int: [RewrittenLine]] = [:]
        for pageIndex in targetPages {
            guard let page = document.page(at: pageIndex) else { continue }
            var lines: [RewrittenLine] = []
            if let store {
                for item in store.allCommittedTextItems(onPage: pageIndex) {
                    if item.isDeleted {
                        let replacedNorm = item.baselineRect.isEmpty ? .zero : normalizedRect(for: item.baselineRect, on: page)
                        lines.append(RewrittenLine(
                            text: "",
                            rect: .zero,
                            replacedRect: item.baselineRect,
                            normalizedRect: .zero,
                            replacedNormalizedRect: replacedNorm
                        ))
                    } else {
                        let norm = item.rect.isEmpty ? .zero : normalizedRect(for: item.rect, on: page)
                        let replacedNorm = item.baselineRect.isEmpty ? .zero : normalizedRect(for: item.baselineRect, on: page)
                        lines.append(RewrittenLine(
                            text: item.attributedText.string,
                            rect: item.rect,
                            replacedRect: item.baselineRect,
                            normalizedRect: norm,
                            replacedNormalizedRect: replacedNorm
                        ))
                    }
                }
            }
            for ann in page.annotations {
                let annType = ann.type ?? ""
                guard annType == "FreeText" || annType == "Text" else { continue }
                let text = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else { continue }
                let norm = ann.bounds.isEmpty ? .zero : normalizedRect(for: ann.bounds, on: page)
                lines.append(RewrittenLine(
                    text: text,
                    rect: ann.bounds,
                    replacedRect: .zero,
                    normalizedRect: norm,
                    replacedNormalizedRect: .zero
                ))
            }
            if !lines.isEmpty {
                byPage[pageIndex] = lines
            }
        }
        return byPage
    }

    public func search(
        query: String,
        document: PDFDocument,
        pageHotspots: [Int: [Hotspot]],
        isFuzzy: Bool,
        maxResults: Int = 1000
    ) async -> [PDFSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        // Read on the main actor, where the store lives, and carried into the search.
        let rewritten = await MainActor.run { Self.rewrittenLines(in: document) }

        return await Task.detached(priority: .userInitiated) { [self] in
            self.searchNow(query: trimmed, document: document, pageHotspots: pageHotspots, isFuzzy: isFuzzy, maxResults: maxResults, rewritten: rewritten)
        }.value
    }
    
    /// Runs the search on the calling thread. `document` must not be in use on any other thread.
    public func searchNow(
        query: String,
        document: PDFDocument,
        pageHotspots: [Int: [Hotspot]],
        isFuzzy: Bool,
        maxResults: Int = 1000,
        rewritten: [Int: [RewrittenLine]] = [:]
    ) -> [PDFSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }
        return isFuzzy
            ? searchFuzzy(query: trimmed, document: document, pageHotspots: pageHotspots, maxResults: maxResults, rewritten: rewritten)
            : searchExact(query: trimmed, document: document, pageHotspots: pageHotspots, maxResults: maxResults, rewritten: rewritten)
    }
    
    /// Replaces each match's selection with its character range(s), so the result can be handed to another
    /// thread and re-attached to a different copy of the same document with `attachingSelections`.
    public static func detachingSelections(_ matches: [PDFSearchMatch]) -> [PDFSearchMatch] {
        matches.map { match in
            var detached = match
            if let selection = match.selection, let page = selection.pages.first {
                let count = selection.numberOfTextRanges(on: page)
                if count > 0 {
                    var ranges: [NSRange] = []
                    ranges.reserveCapacity(count)
                    for i in 0..<count {
                        let r = selection.range(at: i, on: page)
                        if r.location != NSNotFound && r.length > 0 {
                            ranges.append(r)
                        }
                    }
                    detached.textRange = ranges.first
                    if ranges.count > 1 {
                        detached.textRanges = ranges
                    }
                }
            }
            detached.selection = nil
            return detached
        }
    }
    
    /// Rebuilds selections on `document` for matches that carry character range(s).
    public static func attachingSelections(_ matches: [PDFSearchMatch], in document: PDFDocument) -> [PDFSearchMatch] {
        var utf16LenByPage: [Int: Int] = [:]
        return matches.map { match in
            guard match.selection == nil,
                  let page = document.page(at: match.pageIndex) else { return match }
            let utf16Len: Int
            if let cached = utf16LenByPage[match.pageIndex] {
                utf16Len = cached
            } else {
                let len = (page.string ?? "").utf16.count
                utf16LenByPage[match.pageIndex] = len
                utf16Len = len
            }
            var attached = match
            if let ranges = match.textRanges, !ranges.isEmpty {
                var combined: PDFSelection? = nil
                for r in ranges {
                    guard r.location >= 0, r.length > 0, r.location + r.length <= utf16Len,
                          let s = page.selection(for: r) else { continue }
                    if let existing = combined {
                        existing.add(s)
                    } else {
                        combined = s
                    }
                }
                attached.selection = combined
            } else if let range = match.textRange,
                      range.location >= 0, range.length > 0, range.location + range.length <= utf16Len {
                attached.selection = page.selection(for: range)
            }
            return attached
        }
    }

    // MARK: - Healed-Line Search Helpers (Recovers Mid-Word PDFKit Splits)

    static func normalizedRect(for pageRect: CGRect, on page: PDFPage) -> CGRect {
        let pageBounds = page.bounds(for: .mediaBox)
        guard pageBounds.width > 0 && pageBounds.height > 0 else { return .zero }
        let nx = max(0.0, (pageRect.origin.x - pageBounds.origin.x) / pageBounds.width)
        let ny = max(0.0, (pageBounds.height - (pageRect.origin.y - pageBounds.origin.y) - pageRect.height) / pageBounds.height)
        let nw = min(1.0 - nx, pageRect.width / pageBounds.width)
        let nh = min(1.0 - ny, pageRect.height / pageBounds.height)
        return CGRect(x: nx, y: ny, width: nw, height: nh)
    }

    private static func selectionAndRect(
        for matchRange: NSRange,
        in line: NativePDFExtractor.HealedVisualLine,
        on page: PDFPage
    ) -> (selection: PDFSelection?, pageRect: CGRect) {
        let matchEnd = matchRange.location + matchRange.length
        var combinedSelection: PDFSelection? = nil
        var unionRect = CGRect.null

        for seg in line.segments {
            let segStart = seg.rangeInLine.location
            let segEnd = segStart + seg.rangeInLine.length
            let ovStart = max(matchRange.location, segStart)
            let ovEnd = min(matchEnd, segEnd)
            guard ovEnd > ovStart else { continue }

            let localStart = ovStart - segStart
            let localEnd = ovEnd - segStart
            var pieceSel: PDFSelection? = nil

            if seg.selection.numberOfTextRanges(on: page) == 1,
               localStart >= 0,
               localEnd - 1 < seg.rawUTF16Offsets.count {
                let pageRange = seg.selection.range(at: 0, on: page)
                if pageRange.location != NSNotFound && pageRange.length > 0 {
                    let rawStart = seg.rawUTF16Offsets[localStart]
                    let rawEnd = seg.rawUTF16Offsets[localEnd - 1] + 1
                    let clampedLen = min(pageRange.length - rawStart, rawEnd - rawStart)
                    if rawStart >= 0 && clampedLen > 0 {
                        let subRange = NSRange(location: pageRange.location + rawStart, length: clampedLen)
                        if let tight = page.selection(for: subRange),
                           !(tight.string?.isEmpty ?? true) {
                            pieceSel = tight
                        }
                    }
                }
            }
            let finalPiece = pieceSel ?? seg.selection
            if let existing = combinedSelection {
                existing.add(finalPiece)
            } else if let copy = finalPiece.copy() as? PDFSelection {
                combinedSelection = copy
            } else {
                combinedSelection = finalPiece
            }
            let b = finalPiece.bounds(for: page)
            if !b.isNull && b.width > 0 && b.height > 0 {
                unionRect = unionRect.isNull ? b : unionRect.union(b)
            } else {
                unionRect = unionRect.isNull ? seg.pageRect : unionRect.union(seg.pageRect)
            }
        }
        return (combinedSelection, unionRect.isNull ? line.pageRect : unionRect)
    }

    private static func isRectCovered(_ candidate: CGRect, by existingBoxes: [CGRect]) -> Bool {
        existingBoxes.contains { box in
            let inter = box.intersection(candidate)
            guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
            let interArea = inter.width * inter.height
            let minArea = max(0.00005, min(box.width * box.height, candidate.width * candidate.height))
            return (interArea / minArea) > 0.35
        }
    }

    /// Scans `document` using healed visual lines to recover exact matches broken by mid-word `\n` splits
    /// (e.g. Skia/Type3 PDFs where `"reprodu\nctive"` or `"speculu\nm"` breaks `PDFDocument.findString`).
    private func collectHealedExactMatches(
        query: String,
        document: PDFDocument,
        digitalMatchesByPage: inout [Int: [CGRect]],
        maxToAdd: Int,
        /// Pages an edit has rewritten. They skip the cheap pre-filter below, because that filter
        /// reads PDFKit's text layer and the layer does not know about the edit.
        rewrittenPages: Set<Int> = []
    ) -> [PDFSearchMatch] {
        guard maxToAdd > 0 else { return [] }
        let foldedQueryNoSpaces = Self.normalize(query).replacingOccurrences(of: " ", with: "")
        guard !foldedQueryNoSpaces.isEmpty else { return [] }

        var added: [PDFSearchMatch] = []
        let totalPages = document.pageCount
        for pageIdx in 0..<totalPages {
            if Task.isCancelled || added.count >= maxToAdd { break }
            guard let page = document.page(at: pageIdx) else { continue }

            // A page an edit has rewritten is read line by line without asking PDFKit first.
            // The pre-filter below is a cheap way to skip pages that cannot hold the query, but
            // it asks `page.string` — the layer that still describes the page as it was opened.
            // On an edited page that layer knows neither the words the edit added nor that the
            // ones it replaced are gone, so the filter threw the page away before the reader
            // that can see the new text ever ran, and nothing typed into a line was findable
            // until the file had been saved and reopened.
            let isRewritten = rewrittenPages.contains(pageIdx)

            guard isRewritten || (page.string.map { !$0.isEmpty && ($0.contains("\n") || $0.contains("\r")) } ?? false) else { continue }
            let rawPageText = page.string ?? ""

            let foldedRaw = rawPageText.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let collapsed = foldedRaw.replacingOccurrences(of: "[\r\n\\s]+", with: "", options: .regularExpression)
            let mightMatch: Bool
            if collapsed.contains(foldedQueryNoSpaces) {
                mightMatch = true
            } else if foldedQueryNoSpaces.count >= 4 {
                // Out-of-order fragment guard: PDFKit occasionally emits same-line fragments out of reading order
                let qChars = Array(foldedQueryNoSpaces)
                let mid = qChars.count / 2
                let left = String(qChars[0..<mid])
                let right = String(qChars[mid...])
                func containsAnyChunk(of half: String, in haystack: String) -> Bool {
                    let h = Array(half)
                    let k = min(3, h.count)
                    guard k > 0 else { return true }
                    if h.count <= k { return haystack.contains(half) }
                    for i in 0...(h.count - k) {
                        if haystack.contains(String(h[i..<(i + k)])) { return true }
                    }
                    return false
                }
                mightMatch = containsAnyChunk(of: left, in: foldedRaw) && containsAnyChunk(of: right, in: foldedRaw)
            } else {
                mightMatch = false
            }
            guard isRewritten || mightMatch else { continue }

            let healedLines = NativePDFExtractor.healedVisualLines(for: page)
            guard !healedLines.isEmpty else { continue }

            for line in healedLines {
                if added.count >= maxToAdd { break }
                let nsLine = line.text as NSString
                var searchLoc = 0
                while searchLoc < nsLine.length && added.count < maxToAdd {
                    let rem = NSRange(location: searchLoc, length: nsLine.length - searchLoc)
                    let found = nsLine.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: rem)
                    guard found.location != NSNotFound && found.length > 0 else { break }
                    searchLoc = found.location + found.length

                    let (sel, pRect) = Self.selectionAndRect(for: found, in: line, on: page)
                    let normBox = Self.normalizedRect(for: pRect, on: page)
                    if normBox.width > 0 && normBox.height > 0,
                       Self.isRectCovered(normBox, by: digitalMatchesByPage[pageIdx] ?? []) {
                        continue
                    }

                    let snippet = Self.cleanOCRSnippet(text: line.text, query: query)
                    added.append(PDFSearchMatch(
                        pageIndex: pageIdx,
                        layer: .digitalText,
                        matchedText: nsLine.substring(with: found),
                        snippet: snippet,
                        selection: sel,
                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                        isExact: true
                    ))
                    if normBox.width > 0 && normBox.height > 0 {
                        digitalMatchesByPage[pageIdx, default: []].append(normBox)
                    }
                }
            }
        }
        return added
    }
    
    // MARK: - 1. Exact Search
    
    private func collectRewrittenExactMatches(
        query: String,
        document: PDFDocument,
        rewritten: [Int: [RewrittenLine]],
        maxToAdd: Int,
        replacedBoxesByPage: inout [Int: [CGRect]],
        digitalBoxesByPage: inout [Int: [CGRect]]
    ) -> [PDFSearchMatch] {
        var added: [PDFSearchMatch] = []
        let normalizedQuery = query
            .replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return [] }

        for (pageIdx, lines) in rewritten.sorted(by: { $0.key < $1.key }) {
            guard let page = document.page(at: pageIdx) else { continue }
            for line in lines {
                if !line.replacedRect.isEmpty {
                    let oldBox = Self.normalizedRect(for: line.replacedRect, on: page)
                    if oldBox.width > 0 && oldBox.height > 0 {
                        replacedBoxesByPage[pageIdx, default: []].append(oldBox)
                        digitalBoxesByPage[pageIdx, default: []].append(oldBox)
                    }
                }
                if !line.rect.isEmpty {
                    let newBox = Self.normalizedRect(for: line.rect, on: page)
                    if newBox.width > 0 && newBox.height > 0 {
                        digitalBoxesByPage[pageIdx, default: []].append(newBox)
                    }
                }
                guard added.count < maxToAdd, !line.text.isEmpty else { continue }
                let haystackStr = line.text.replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
                let nsHaystack = haystackStr as NSString
                let box = line.rect.isEmpty ? .zero : Self.normalizedRect(for: line.rect, on: page)
                let matchRect: CGRect? = line.rect.isEmpty ? nil : line.rect

                var searchLoc = 0
                while searchLoc < nsHaystack.length && added.count < maxToAdd {
                    let rem = NSRange(location: searchLoc, length: nsHaystack.length - searchLoc)
                    let found = nsHaystack.range(of: normalizedQuery, options: [.caseInsensitive, .diacriticInsensitive], range: rem)
                    guard found.location != NSNotFound && found.length > 0 else { break }
                    searchLoc = found.location + found.length
                    added.append(PDFSearchMatch(
                        pageIndex: pageIdx,
                        layer: .digitalText,
                        matchedText: nsHaystack.substring(with: found),
                        snippet: Self.cleanOCRSnippet(text: haystackStr, query: normalizedQuery),
                        selection: nil,
                        normalizedRect: (box.width > 0 && box.height > 0) ? box : nil,
                        matchRect: matchRect,
                        isExact: true
                    ))
                }
            }
        }
        return added
    }

    private func searchExact(
        query: String,
        document: PDFDocument,
        pageHotspots: [Int: [Hotspot]],
        maxResults: Int,
        /// The lines an edit has rewritten, which only the store knows about.
        rewritten: [Int: [RewrittenLine]] = [:]
    ) -> [PDFSearchMatch] {
        var results: [PDFSearchMatch] = []
        var digitalMatchesByPage: [Int: [CGRect]] = [:]
        var replacedBoxesByPage: [Int: [CGRect]] = [:]

        // 0. Lines an edit has rewritten (or deleted) and FreeText/Note annotations.
        // Mask `replacedRect` first so native PDFKit matches and OCR hotspots never return old or deleted text,
        // while still allowing all unedited lines on the same page to match normally.
        results.append(contentsOf: collectRewrittenExactMatches(
            query: query,
            document: document,
            rewritten: rewritten,
            maxToAdd: maxResults,
            replacedBoxesByPage: &replacedBoxesByPage,
            digitalBoxesByPage: &digitalMatchesByPage
        ))

        // 1. Digital Vector Text Layer via native PDFKit findString with diacritic & case insensitivity
        let selections = document.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
        for sel in selections {
            if results.count >= maxResults { break }
            guard let page = sel.pages.first else { continue }
            let pageIdx = document.index(for: page)
            guard pageIdx != NSNotFound else { continue }

            let selBounds = sel.bounds(for: page)
            let normBox = Self.normalizedRect(for: selBounds, on: page)
            if normBox.width > 0 && normBox.height > 0,
               Self.isRectCovered(normBox, by: replacedBoxesByPage[pageIdx] ?? []) {
                continue
            }

            let snippet = Self.makeSentenceSnippet(from: sel, query: query)
            results.append(PDFSearchMatch(
                pageIndex: pageIdx,
                layer: .digitalText,
                matchedText: query,
                snippet: snippet,
                selection: sel,
                normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                isExact: true
            ))
            
            if normBox.width > 0 && normBox.height > 0 {
                digitalMatchesByPage[pageIdx, default: []].append(normBox)
            }
        }

        // 1b. Healed visual-line pass: catches words split across mid-word `\n` (Skia / Type3 PDFs)
        if results.count < maxResults {
            let healedMatches = collectHealedExactMatches(
                query: query,
                document: document,
                digitalMatchesByPage: &digitalMatchesByPage,
                maxToAdd: maxResults - results.count,
                rewrittenPages: Set(rewritten.keys)
            )
            results.append(contentsOf: healedMatches)
        }
        
        // 2. Vision OCR / Figure Text Layer via cached hotspots (deduplicating against digital text)
        let normalizedQuery = Self.normalize(query)
        for (pageIdx, spots) in pageHotspots {
            if results.count >= maxResults { break }
            let digitalBoxesOnPage = digitalMatchesByPage[pageIdx] ?? []
            
            for spot in spots where spot.kind == .text {
                guard let text = spot.text else { continue }
                let normalizedSpotText = Self.normalize(text)
                if normalizedSpotText.contains(normalizedQuery) {
                    let spotRect = spot.normalizedRect
                    let isAlreadyCoveredByDigitalText = digitalBoxesOnPage.contains { dBox in
                        let inter = dBox.intersection(spotRect)
                        guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
                        let interArea = inter.width * inter.height
                        let minArea = max(0.0001, min(dBox.width * dBox.height, spotRect.width * spotRect.height))
                        return (interArea / minArea) > 0.25
                    }
                    if isAlreadyCoveredByDigitalText { continue }
                    
                    let snippet = Self.cleanOCRSnippet(text: text, query: query)
                    results.append(PDFSearchMatch(
                        pageIndex: pageIdx,
                        layer: .figureOCR,
                        matchedText: query,
                        snippet: snippet,
                        hotspotId: spot.id,
                        normalizedRect: spot.normalizedRect,
                        isExact: true
                    ))
                }
            }
        }
        
        // Sort naturally by page index and vertical reading order
        results.sort { a, b in
            if a.pageIndex != b.pageIndex {
                return a.pageIndex < b.pageIndex
            }
            if let rectA = a.normalizedRect, let rectB = b.normalizedRect {
                return rectA.origin.y < rectB.origin.y
            }
            return false
        }
        
        return results
    }
    
    // MARK: - 2. Intelligent Fuzzy Search
    
    private func searchFuzzy(
        query: String,
        document: PDFDocument,
        pageHotspots: [Int: [Hotspot]],
        maxResults: Int,
        rewritten: [Int: [RewrittenLine]] = [:]
    ) -> [PDFSearchMatch] {
        var exactResults: [PDFSearchMatch] = []
        var fuzzyResults: [PDFSearchMatch] = []
        var digitalBoxesByPage: [Int: [CGRect]] = [:]
        var replacedBoxesByPage: [Int: [CGRect]] = [:]
        
        let rawTokens = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return [] }

        // 0. Exact matches in live edited text blocks & annotations (and mask replaced/deleted rects).
        exactResults.append(contentsOf: collectRewrittenExactMatches(
            query: query,
            document: document,
            rewritten: rewritten,
            maxToAdd: maxResults,
            replacedBoxesByPage: &replacedBoxesByPage,
            digitalBoxesByPage: &digitalBoxesByPage
        ))
        
        // 1. Exact phrase matches first (always top priority)
        let phraseSelections = document.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
        for sel in phraseSelections {
            if exactResults.count >= maxResults { break }
            guard let page = sel.pages.first else { continue }
            let pageIdx = document.index(for: page)
            guard pageIdx != NSNotFound else { continue }

            let selBounds = sel.bounds(for: page)
            let normBox = Self.normalizedRect(for: selBounds, on: page)
            if normBox.width > 0 && normBox.height > 0,
               Self.isRectCovered(normBox, by: replacedBoxesByPage[pageIdx] ?? []) {
                continue
            }
            
            let snippet = Self.makeSentenceSnippet(from: sel, query: query)
            exactResults.append(PDFSearchMatch(
                pageIndex: pageIdx,
                layer: .digitalText,
                matchedText: query,
                snippet: snippet,
                selection: sel,
                normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                isExact: true
            ))
            
            if normBox.width > 0 && normBox.height > 0 {
                digitalBoxesByPage[pageIdx, default: []].append(normBox)
            }
        }

        // 1b. Healed visual-line exact phrase matches (catches mid-word `\n` splits before falling back to fuzzy)
        if exactResults.count < maxResults {
            let healedExact = collectHealedExactMatches(
                query: query,
                document: document,
                digitalMatchesByPage: &digitalBoxesByPage,
                maxToAdd: maxResults - exactResults.count,
                rewrittenPages: Set(rewritten.keys)
            )
            exactResults.append(contentsOf: healedExact)
        }
        
        // 2. Token Matching (Multi-word phrase vs single token)
        let isMultiToken = rawTokens.count > 1
        let queryTokens = isMultiToken ? rawTokens.filter { $0.count > 1 } : rawTokens
        guard !queryTokens.isEmpty else { return exactResults }
        
        let wordRegex = try? NSRegularExpression(pattern: "\\b[\\w'-]+\\b")
        let totalPages = document.pageCount
        var seenSnippets = Set<String>(exactResults.map { "\($0.pageIndex)_\($0.snippet)" })

        // 0b. Fuzzy token matches inside live edited text blocks & annotations.
        for (pageIdx, lines) in rewritten.sorted(by: { $0.key < $1.key }) {
            if (exactResults.count + fuzzyResults.count) >= maxResults { break }
            guard let page = document.page(at: pageIdx) else { continue }
            for line in lines where !line.text.isEmpty {
                if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                let words = line.text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).filter { !$0.isEmpty }
                let matchedWord: String?
                if isMultiToken {
                    var matchedTokens = Set<String>()
                    var firstWord: String?
                    for w in words {
                        for qTok in queryTokens where !matchedTokens.contains(qTok) && Self.isFuzzyMatch(candidate: w, query: qTok) {
                            matchedTokens.insert(qTok)
                            if firstWord == nil { firstWord = w }
                        }
                    }
                    let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
                    matchedWord = matchedTokens.count >= minRequired ? (firstWord ?? query) : nil
                } else {
                    let singleQuery = queryTokens[0]
                    matchedWord = words.first { Self.isFuzzyMatch(candidate: $0, query: singleQuery) }
                }
                if let matchedWord {
                    let snippet = Self.cleanOCRSnippet(text: line.text, query: matchedWord)
                    let key = "\(pageIdx)_\(snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        let box = line.rect.isEmpty ? .zero : Self.normalizedRect(for: line.rect, on: page)
                        fuzzyResults.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .digitalText,
                            matchedText: matchedWord,
                            snippet: snippet,
                            selection: nil,
                            normalizedRect: (box.width > 0 && box.height > 0) ? box : nil,
                            matchRect: line.rect.isEmpty ? nil : line.rect,
                            isExact: false
                        ))
                    }
                }
            }
        }
        
        for pageIdx in 0..<totalPages {
            if Task.isCancelled || (exactResults.count + fuzzyResults.count) >= maxResults { break }
            guard let page = document.page(at: pageIdx) else { continue }
            
            // A. Digital Text on Page
            if let pageText = page.string, !pageText.isEmpty, let regex = wordRegex {
                let nsString = pageText as NSString
                let wordMatches = regex.matches(in: pageText, range: NSRange(location: 0, length: nsString.length))
                
                if isMultiToken {
                    // For multi-token queries: Find candidate words that match tokens
                    var tokenMatches: [String: [(range: NSRange, word: String)]] = [:]
                    for match in wordMatches {
                        let word = nsString.substring(with: match.range)
                        for qTok in queryTokens {
                            if Self.isFuzzyMatch(candidate: word, query: qTok) {
                                tokenMatches[qTok, default: []].append((match.range, word))
                            }
                        }
                    }
                    
                    // Only match if ALL query tokens (or at least `minRequired` for 3+ tokens) appear on the page
                    let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
                    if tokenMatches.keys.count >= minRequired,
                       let bestHit = Self.bestProximityAnchorMatch(
                           queryTokens: queryTokens,
                           tokenMatches: tokenMatches,
                           minRequired: minRequired
                       ) {
                        // If proximity match found
                        if let sel = Self.preciseSelection(for: bestHit.range, word: bestHit.word, on: page) {
                            let normBox = Self.normalizedRect(for: sel.bounds(for: page), on: page)
                            if !(normBox.width > 0 && normBox.height > 0
                                && Self.isRectCovered(normBox, by: replacedBoxesByPage[pageIdx] ?? [])) {
                                let snippet = Self.makeSentenceSnippet(from: sel, query: query)
                                let key = "\(pageIdx)_\(snippet)"
                                if !seenSnippets.contains(key) {
                                    seenSnippets.insert(key)
                                    fuzzyResults.append(PDFSearchMatch(
                                        pageIndex: pageIdx,
                                        layer: .digitalText,
                                        matchedText: bestHit.word,
                                        snippet: snippet,
                                        selection: sel,
                                        isExact: false
                                    ))
                                }
                            }
                        }
                    }
                } else {
                    // Single-token query: fuzzy search for the word
                    let singleQuery = queryTokens[0]
                    for match in wordMatches {
                        if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                        let word = nsString.substring(with: match.range)
                        
                        if Self.isFuzzyMatch(candidate: word, query: singleQuery) {
                            if let sel = Self.preciseSelection(for: match.range, word: word, on: page) {
                                let normBox = Self.normalizedRect(for: sel.bounds(for: page), on: page)
                                if normBox.width > 0 && normBox.height > 0,
                                   Self.isRectCovered(normBox, by: replacedBoxesByPage[pageIdx] ?? []) {
                                    continue
                                }
                                let snippet = Self.makeSentenceSnippet(from: sel, query: word)
                                let key = "\(pageIdx)_\(snippet)"
                                if !seenSnippets.contains(key) {
                                    seenSnippets.insert(key)
                                    fuzzyResults.append(PDFSearchMatch(
                                        pageIndex: pageIdx,
                                        layer: .digitalText,
                                        matchedText: word,
                                        snippet: snippet,
                                        selection: sel,
                                        isExact: false
                                    ))
                                }
                            }
                        }
                    }
                }

                // A2. Healed-line fuzzy fallback when page contains mid-word line splits (e.g. "speculu\nm")
                if (exactResults.count + fuzzyResults.count) < maxResults,
                   pageText.range(of: #"[A-Za-z]\r?\n[a-z]"#, options: .regularExpression) != nil {
                    let healedLines = NativePDFExtractor.healedVisualLines(for: page)
                    for line in healedLines {
                        if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                        let nsLine = line.text as NSString
                        let lineWords = regex.matches(in: line.text, range: NSRange(location: 0, length: nsLine.length))
                        if isMultiToken {
                            var matchedTokens = Set<String>()
                            var firstMatchRange: NSRange? = nil
                            var firstMatchWord: String = query
                            for wm in lineWords {
                                let w = nsLine.substring(with: wm.range)
                                for qTok in queryTokens where !matchedTokens.contains(qTok) && Self.isFuzzyMatch(candidate: w, query: qTok) {
                                    matchedTokens.insert(qTok)
                                    if firstMatchRange == nil {
                                        firstMatchRange = wm.range
                                        firstMatchWord = w
                                    }
                                }
                            }
                            let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
                            if matchedTokens.count >= minRequired, let mRange = firstMatchRange {
                                let (sel, pRect) = Self.selectionAndRect(for: mRange, in: line, on: page)
                                let normBox = Self.normalizedRect(for: pRect, on: page)
                                if normBox.width > 0 && normBox.height > 0,
                                   Self.isRectCovered(normBox, by: digitalBoxesByPage[pageIdx] ?? []) {
                                    continue
                                }
                                let snippet = Self.cleanOCRSnippet(text: line.text, query: query)
                                let key = "\(pageIdx)_\(snippet)"
                                if !seenSnippets.contains(key) {
                                    seenSnippets.insert(key)
                                    fuzzyResults.append(PDFSearchMatch(
                                        pageIndex: pageIdx,
                                        layer: .digitalText,
                                        matchedText: firstMatchWord,
                                        snippet: snippet,
                                        selection: sel,
                                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                                        isExact: false
                                    ))
                                    if normBox.width > 0 && normBox.height > 0 {
                                        digitalBoxesByPage[pageIdx, default: []].append(normBox)
                                    }
                                }
                            }
                        } else {
                            let singleQuery = queryTokens[0]
                            for wm in lineWords {
                                if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                                let w = nsLine.substring(with: wm.range)
                                guard Self.isFuzzyMatch(candidate: w, query: singleQuery) else { continue }
                                let (sel, pRect) = Self.selectionAndRect(for: wm.range, in: line, on: page)
                                let normBox = Self.normalizedRect(for: pRect, on: page)
                                if normBox.width > 0 && normBox.height > 0,
                                   Self.isRectCovered(normBox, by: digitalBoxesByPage[pageIdx] ?? []) {
                                    continue
                                }
                                let snippet = Self.cleanOCRSnippet(text: line.text, query: w)
                                let key = "\(pageIdx)_\(snippet)"
                                if !seenSnippets.contains(key) {
                                    seenSnippets.insert(key)
                                    fuzzyResults.append(PDFSearchMatch(
                                        pageIndex: pageIdx,
                                        layer: .digitalText,
                                        matchedText: w,
                                        snippet: snippet,
                                        selection: sel,
                                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                                        isExact: false
                                    ))
                                    if normBox.width > 0 && normBox.height > 0 {
                                        digitalBoxesByPage[pageIdx, default: []].append(normBox)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            
            // B. OCR Hotspots on Page (deduplicating against digital text)
            if let spots = pageHotspots[pageIdx] {
                let digitalBoxesOnPage = digitalBoxesByPage[pageIdx] ?? []
                for spot in spots where spot.kind == .text {
                    guard let text = spot.text else { continue }
                    let words = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                    
                    let hasMatch: Bool
                    if isMultiToken {
                        var matchedTokens = Set<String>()
                        for w in words {
                            for qTok in queryTokens {
                                if !matchedTokens.contains(qTok) && Self.isFuzzyMatch(candidate: w, query: qTok) {
                                    matchedTokens.insert(qTok)
                                }
                            }
                        }
                        let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
                        hasMatch = matchedTokens.count >= minRequired
                    } else {
                        let singleQuery = queryTokens[0]
                        hasMatch = words.contains { Self.isFuzzyMatch(candidate: $0, query: singleQuery) }
                    }
                    
                    if hasMatch {
                        let spotRect = spot.normalizedRect
                        let isAlreadyCovered = digitalBoxesOnPage.contains { dBox in
                            let inter = dBox.intersection(spotRect)
                            guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
                            let interArea = inter.width * inter.height
                            let minArea = max(0.0001, min(dBox.width * dBox.height, spotRect.width * spotRect.height))
                            return (interArea / minArea) > 0.25
                        }
                        if isAlreadyCovered { continue }
                        
                        let snippet = Self.cleanOCRSnippet(text: text, query: query)
                        let key = "\(pageIdx)_\(snippet)"
                        if !seenSnippets.contains(key) {
                            seenSnippets.insert(key)
                            fuzzyResults.append(PDFSearchMatch(
                                pageIndex: pageIdx,
                                layer: .figureOCR,
                                matchedText: query,
                                snippet: snippet,
                                hotspotId: spot.id,
                                normalizedRect: spot.normalizedRect,
                                isExact: false
                            ))
                        }
                    }
                }
            }
        }
        
        var combined = exactResults
        combined.append(contentsOf: fuzzyResults)
        return combined
    }

    // MARK: - 3. Indexed High-Speed Search (3,000+ Pages in < 30 ms)

    struct IndexedPageCallbacks: Sendable {
        let normalizedRects: @Sendable (Int, [NSRange]) async -> [CGRect]
        let healedExact: @Sendable (Int, String, [CGRect], Int) async -> [PDFSearchMatch]
        let healedFuzzy: @Sendable (Int, String, [String], Bool, [CGRect], Int) async -> [PDFSearchMatch]
    }

    /// Collects exact mid-word `\n` healed matches on a single page (safe to call inside a background lane actor).
    static func collectHealedExactMatchesOnPage(
        page: PDFPage,
        pageIndex: Int,
        query: String,
        existingBoxes: [CGRect],
        maxToAdd: Int
    ) -> [PDFSearchMatch] {
        guard maxToAdd > 0 else { return [] }
        let healedLines = NativePDFExtractor.healedVisualLines(for: page)
        guard !healedLines.isEmpty else { return [] }

        var digitalBoxes = existingBoxes
        var added: [PDFSearchMatch] = []
        for line in healedLines {
            if added.count >= maxToAdd { break }
            let nsLine = line.text as NSString
            var searchLoc = 0
            while searchLoc < nsLine.length && added.count < maxToAdd {
                let rem = NSRange(location: searchLoc, length: nsLine.length - searchLoc)
                let found = nsLine.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: rem)
                guard found.location != NSNotFound && found.length > 0 else { break }
                searchLoc = found.location + found.length

                let (sel, pRect) = selectionAndRect(for: found, in: line, on: page)
                let normBox = normalizedRect(for: pRect, on: page)
                if normBox.width > 0 && normBox.height > 0,
                   isRectCovered(normBox, by: digitalBoxes) {
                    continue
                }

                let snippet = makeSnippet(in: line.text, matchRange: found)
                added.append(PDFSearchMatch(
                    pageIndex: pageIndex,
                    layer: .digitalText,
                    matchedText: nsLine.substring(with: found),
                    snippet: snippet,
                    selection: sel,
                    normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                    isExact: true
                ))
                if normBox.width > 0 && normBox.height > 0 {
                    digitalBoxes.append(normBox)
                }
            }
        }
        return added
    }

    /// Collects fuzzy mid-word `\n` healed matches on a single page (safe to call inside a background lane actor).
    static func collectHealedFuzzyMatchesOnPage(
        page: PDFPage,
        pageIndex: Int,
        query: String,
        queryTokens: [String],
        isMultiToken: Bool,
        existingBoxes: [CGRect],
        maxToAdd: Int
    ) -> [PDFSearchMatch] {
        guard maxToAdd > 0 else { return [] }
        let healedLines = NativePDFExtractor.healedVisualLines(for: page)
        guard !healedLines.isEmpty else { return [] }

        var digitalBoxes = existingBoxes
        var added: [PDFSearchMatch] = []
        let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
        let normTokens = queryTokens.map { (raw: $0, norm: normalize($0), chars: Array(normalize($0))) }

        for line in healedLines {
            if added.count >= maxToAdd { break }
            let lineWords = PDFSearchIndex.scanWordsWithRanges(in: line.text)
            guard !lineWords.isEmpty else { continue }

            if isMultiToken {
                var matchedTokens = Set<String>()
                var firstMatchRange: NSRange? = nil
                var firstMatchWord: String = query
                for wm in lineWords {
                    for qt in normTokens where !matchedTokens.contains(qt.raw)
                        && isFuzzyMatchNormalized(candidateNorm: wm.normalized, queryNorm: qt.norm, queryChars: qt.chars) {
                        matchedTokens.insert(qt.raw)
                        if firstMatchRange == nil {
                            firstMatchRange = wm.range
                            firstMatchWord = wm.word
                        }
                    }
                }
                if matchedTokens.count >= minRequired, let mRange = firstMatchRange {
                    let (sel, pRect) = selectionAndRect(for: mRange, in: line, on: page)
                    let normBox = normalizedRect(for: pRect, on: page)
                    if normBox.width > 0 && normBox.height > 0,
                       isRectCovered(normBox, by: digitalBoxes) {
                        continue
                    }
                    let snippet = makeSnippet(in: line.text, matchRange: mRange)
                    added.append(PDFSearchMatch(
                        pageIndex: pageIndex,
                        layer: .digitalText,
                        matchedText: firstMatchWord,
                        snippet: snippet,
                        selection: sel,
                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                        isExact: false
                    ))
                    if normBox.width > 0 && normBox.height > 0 {
                        digitalBoxes.append(normBox)
                    }
                }
            } else if let qt = normTokens.first {
                for wm in lineWords {
                    if added.count >= maxToAdd { break }
                    guard isFuzzyMatchNormalized(candidateNorm: wm.normalized, queryNorm: qt.norm, queryChars: qt.chars) else { continue }
                    let (sel, pRect) = selectionAndRect(for: wm.range, in: line, on: page)
                    let normBox = normalizedRect(for: pRect, on: page)
                    if normBox.width > 0 && normBox.height > 0,
                       isRectCovered(normBox, by: digitalBoxes) {
                        continue
                    }
                    let snippet = makeSnippet(in: line.text, matchRange: wm.range)
                    added.append(PDFSearchMatch(
                        pageIndex: pageIndex,
                        layer: .digitalText,
                        matchedText: wm.word,
                        snippet: snippet,
                        selection: sel,
                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                        isExact: false
                    ))
                    if normBox.width > 0 && normBox.height > 0 {
                        digitalBoxes.append(normBox)
                    }
                }
            }
        }
        return added
    }

    private static func collectRewrittenExactMatchesIndexed(
        query: String,
        rewritten: [Int: [RewrittenLine]],
        maxToAdd: Int,
        replacedBoxesByPage: inout [Int: [CGRect]],
        digitalBoxesByPage: inout [Int: [CGRect]]
    ) -> [PDFSearchMatch] {
        var added: [PDFSearchMatch] = []
        let normalizedQuery = query
            .replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return [] }

        for (pageIdx, lines) in rewritten.sorted(by: { $0.key < $1.key }) {
            for line in lines {
                if !line.replacedNormalizedRect.isEmpty {
                    replacedBoxesByPage[pageIdx, default: []].append(line.replacedNormalizedRect)
                    digitalBoxesByPage[pageIdx, default: []].append(line.replacedNormalizedRect)
                }
                if !line.normalizedRect.isEmpty {
                    digitalBoxesByPage[pageIdx, default: []].append(line.normalizedRect)
                }
                guard added.count < maxToAdd, !line.text.isEmpty else { continue }
                let haystackStr = line.text.replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
                let nsHaystack = haystackStr as NSString
                let matchRect: CGRect? = line.rect.isEmpty ? nil : line.rect
                let normBox = line.normalizedRect

                var searchLoc = 0
                while searchLoc < nsHaystack.length && added.count < maxToAdd {
                    let rem = NSRange(location: searchLoc, length: nsHaystack.length - searchLoc)
                    let found = nsHaystack.range(of: normalizedQuery, options: [.caseInsensitive, .diacriticInsensitive], range: rem)
                    guard found.location != NSNotFound && found.length > 0 else { break }
                    searchLoc = found.location + found.length
                    added.append(PDFSearchMatch(
                        pageIndex: pageIdx,
                        layer: .digitalText,
                        matchedText: nsHaystack.substring(with: found),
                        snippet: makeSnippet(in: haystackStr, matchRange: found),
                        selection: nil,
                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                        matchRect: matchRect,
                        isExact: true
                    ))
                }
            }
        }
        return added
    }

    @concurrent
    func searchIndexed(
        query: String,
        index: PDFSearchIndex,
        callbacks: IndexedPageCallbacks,
        pageHotspots: [Int: [Hotspot]],
        isFuzzy: Bool,
        maxResults: Int = 1000,
        rewritten: [Int: [RewrittenLine]] = [:]
    ) async -> [PDFSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }
        if isFuzzy {
            return await searchFuzzyIndexed(
                query: trimmed,
                index: index,
                callbacks: callbacks,
                pageHotspots: pageHotspots,
                maxResults: maxResults,
                rewritten: rewritten
            )
        } else {
            return await searchExactIndexed(
                query: trimmed,
                index: index,
                callbacks: callbacks,
                pageHotspots: pageHotspots,
                maxResults: maxResults,
                rewritten: rewritten
            )
        }
    }

    private func findRawRanges(of query: String, in rawText: String) -> [NSRange] {
        let raw = rawText as NSString
        let words = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard let first = words.first else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let nonspace = CharacterSet.whitespacesAndNewlines.inverted
        func rest(_ start: Int) -> NSRange { NSRange(location: start, length: raw.length - start) }
        var ranges: [NSRange] = []
        var cursor = 0
        nextHit: while cursor < raw.length {
            let hit = raw.range(of: first, options: options, range: rest(cursor))
            guard hit.location != NSNotFound, hit.length > 0 else { break }
            var end = NSMaxRange(hit)
            for word in words.dropFirst() {
                let start = raw.rangeOfCharacter(from: nonspace, options: [], range: rest(end)).location
                guard start != NSNotFound, start > end else {
                    cursor = NSMaxRange(raw.rangeOfComposedCharacterSequence(at: hit.location))
                    continue nextHit
                }
                let next = raw.range(of: word, options: options.union(.anchored), range: rest(start))
                guard next.location == start, next.length > 0 else {
                    cursor = NSMaxRange(raw.rangeOfComposedCharacterSequence(at: hit.location))
                    continue nextHit
                }
                end = NSMaxRange(next)
            }
            ranges.append(NSRange(location: hit.location, length: end - hit.location))
            cursor = end
        }
        return ranges
    }

    private func searchExactIndexed(
        query: String,
        index: PDFSearchIndex,
        callbacks: IndexedPageCallbacks,
        pageHotspots: [Int: [Hotspot]],
        maxResults: Int,
        rewritten: [Int: [RewrittenLine]]
    ) async -> [PDFSearchMatch] {
        var results: [PDFSearchMatch] = []
        var digitalBoxesByPage: [Int: [CGRect]] = [:]
        var replacedBoxesByPage: [Int: [CGRect]] = [:]
        var matchedRangesByPage: [Int: [NSRange]] = [:]

        results.append(contentsOf: Self.collectRewrittenExactMatchesIndexed(
            query: query,
            rewritten: rewritten,
            maxToAdd: maxResults,
            replacedBoxesByPage: &replacedBoxesByPage,
            digitalBoxesByPage: &digitalBoxesByPage
        ))

        let foldedQuery = Self.normalize(query)
        let collapsedFoldedQuery = PDFSearchIndex.collapseWhitespace(foldedQuery)

        // 1. Indexed exact search across all pages.
        if !collapsedFoldedQuery.isEmpty && results.count < maxResults {
            for pageIdx in 0..<index.pageCount {
                if pageIdx & 255 == 0, Task.isCancelled { return [] }
                if results.count >= maxResults { break }
                guard index.containsFolded(collapsedFoldedQuery, on: pageIdx) else { continue }

                let rawText = index.rawTexts[pageIdx]
                let nsRaw = rawText as NSString
                let ranges = findRawRanges(of: query, in: rawText)
                guard !ranges.isEmpty else { continue }

                let replacedBoxes = replacedBoxesByPage[pageIdx] ?? []
                let normRects: [CGRect]
                if !replacedBoxes.isEmpty {
                    normRects = await callbacks.normalizedRects(pageIdx, ranges)
                } else {
                    normRects = []
                }

                for (i, r) in ranges.enumerated() {
                    if results.count >= maxResults { break }
                    let normBox = (i < normRects.count) ? normRects[i] : .zero
                    if normBox.width > 0 && normBox.height > 0, Self.isRectCovered(normBox, by: replacedBoxes) {
                        continue
                    }
                    let snippet = Self.makeSnippet(in: rawText, matchRange: r)
                    results.append(PDFSearchMatch(
                        pageIndex: pageIdx,
                        layer: .digitalText,
                        matchedText: nsRaw.substring(with: r),
                        snippet: snippet,
                        selection: nil,
                        textRange: r,
                        normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                        isExact: true
                    ))
                    matchedRangesByPage[pageIdx, default: []].append(r)
                    if normBox.width > 0 && normBox.height > 0 {
                        digitalBoxesByPage[pageIdx, default: []].append(normBox)
                    }
                }
            }
        }

        // 1b. Precision mid-word `\n` healed exact pass (runs only on pages with real split-word evidence).
        let foldedNoSpaces = foldedQuery.replacingOccurrences(of: " ", with: "")
        if !foldedNoSpaces.isEmpty && results.count < maxResults && !index.splitEdgesByPage.isEmpty {
            let candidateSplitPages = index.splitEdgesByPage.keys.sorted()
            for pageIdx in candidateSplitPages {
                if Task.isCancelled { return [] }
                if results.count >= maxResults { break }
                guard index.pageMayHaveExactSplitMatch(at: pageIdx, foldedQueryNoSpaces: foldedNoSpaces) else { continue }

                var existingBoxes = digitalBoxesByPage[pageIdx] ?? []
                if let pageRanges = matchedRangesByPage[pageIdx], !pageRanges.isEmpty {
                    let boxes = await callbacks.normalizedRects(pageIdx, pageRanges)
                    for b in boxes where b.width > 0 && b.height > 0 {
                        existingBoxes.append(b)
                    }
                    digitalBoxesByPage[pageIdx] = existingBoxes
                }

                let healed = await callbacks.healedExact(pageIdx, query, existingBoxes, maxResults - results.count)
                for m in healed {
                    if results.count >= maxResults { break }
                    results.append(m)
                    if let box = m.normalizedRect, box.width > 0 && box.height > 0 {
                        digitalBoxesByPage[pageIdx, default: []].append(box)
                    }
                }
            }
        }

        // 2. Figure OCR hotspots layer (only checking digital boxes on pages that actually have OCR text hits).
        if !pageHotspots.isEmpty && results.count < maxResults {
            for pageIdx in pageHotspots.keys.sorted() {
                if results.count >= maxResults { break }
                guard let spots = pageHotspots[pageIdx] else { continue }
                for spot in spots where spot.kind == .text {
                    if results.count >= maxResults { break }
                    guard let text = spot.text else { continue }
                    if Self.normalize(text).contains(foldedQuery) {
                        var digitalBoxes = digitalBoxesByPage[pageIdx] ?? []
                        if let pageRanges = matchedRangesByPage[pageIdx], !pageRanges.isEmpty {
                            let boxes = await callbacks.normalizedRects(pageIdx, pageRanges)
                            for b in boxes where b.width > 0 && b.height > 0 {
                                digitalBoxes.append(b)
                            }
                            matchedRangesByPage[pageIdx] = nil
                            digitalBoxesByPage[pageIdx] = digitalBoxes
                        }
                        if Self.isRectCovered(spot.normalizedRect, by: digitalBoxes) {
                            continue
                        }
                        results.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .figureOCR,
                            matchedText: query,
                            snippet: Self.cleanOCRSnippet(text: text, query: query),
                            hotspotId: spot.id,
                            normalizedRect: spot.normalizedRect,
                            isExact: true
                        ))
                    }
                }
            }
        }

        results.sort { a, b in
            if a.pageIndex != b.pageIndex { return a.pageIndex < b.pageIndex }
            if let ra = a.textRange, let rb = b.textRange, ra.location != rb.location {
                return ra.location < rb.location
            }
            if let rectA = a.normalizedRect, let rectB = b.normalizedRect {
                return rectA.origin.y < rectB.origin.y
            }
            return false
        }
        return results
    }

    private func searchFuzzyIndexed(
        query: String,
        index: PDFSearchIndex,
        callbacks: IndexedPageCallbacks,
        pageHotspots: [Int: [Hotspot]],
        maxResults: Int,
        rewritten: [Int: [RewrittenLine]]
    ) async -> [PDFSearchMatch] {
        var exactResults = await searchExactIndexed(
            query: query,
            index: index,
            callbacks: callbacks,
            pageHotspots: [:],
            maxResults: maxResults,
            rewritten: rewritten
        )
        if Task.isCancelled { return [] }
        if exactResults.count > maxResults {
            exactResults = Array(exactResults.prefix(maxResults))
        }

        let rawTokens = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return exactResults }
        let isMultiToken = rawTokens.count > 1
        let queryTokens = isMultiToken ? rawTokens.filter { $0.count > 1 } : rawTokens
        guard !queryTokens.isEmpty else { return exactResults }

        var digitalBoxesByPage: [Int: [CGRect]] = [:]
        var replacedBoxesByPage: [Int: [CGRect]] = [:]
        var exactRangesByPage: [Int: [NSRange]] = [:]
        for (pageIdx, lines) in rewritten {
            for line in lines {
                if !line.replacedNormalizedRect.isEmpty {
                    replacedBoxesByPage[pageIdx, default: []].append(line.replacedNormalizedRect)
                    digitalBoxesByPage[pageIdx, default: []].append(line.replacedNormalizedRect)
                }
                if !line.normalizedRect.isEmpty {
                    digitalBoxesByPage[pageIdx, default: []].append(line.normalizedRect)
                }
            }
        }
        for match in exactResults {
            if let r = match.textRange {
                exactRangesByPage[match.pageIndex, default: []].append(r)
            }
            if let box = match.normalizedRect {
                digitalBoxesByPage[match.pageIndex, default: []].append(box)
            }
        }

        var seenSnippets = Set<String>(exactResults.map { "\($0.pageIndex)_\($0.snippet)" })
        var fuzzyResults: [PDFSearchMatch] = []

        // 0b. Rewritten lines & annotations fuzzy check.
        let normTokenTuples = queryTokens.map { (raw: $0, norm: Self.normalize($0), chars: Array(Self.normalize($0))) }
        let minRequired = queryTokens.count >= 3 ? (queryTokens.count - 1) : queryTokens.count
        for (pageIdx, lines) in rewritten.sorted(by: { $0.key < $1.key }) {
            if (exactResults.count + fuzzyResults.count) >= maxResults { break }
            for line in lines where !line.text.isEmpty {
                if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                let words = PDFSearchIndex.scanWordsWithRanges(in: line.text)
                let matchedWord: String?
                if isMultiToken {
                    var matchedTokens = Set<String>()
                    var firstWord: String?
                    for w in words {
                        for qt in normTokenTuples where !matchedTokens.contains(qt.raw)
                            && Self.isFuzzyMatchNormalized(candidateNorm: w.normalized, queryNorm: qt.norm, queryChars: qt.chars) {
                            matchedTokens.insert(qt.raw)
                            if firstWord == nil { firstWord = w.word }
                        }
                    }
                    matchedWord = matchedTokens.count >= minRequired ? (firstWord ?? query) : nil
                } else if let qt = normTokenTuples.first {
                    matchedWord = words.first {
                        Self.isFuzzyMatchNormalized(candidateNorm: $0.normalized, queryNorm: qt.norm, queryChars: qt.chars)
                    }?.word
                } else {
                    matchedWord = nil
                }
                if let matchedWord {
                    let snippet = Self.cleanOCRSnippet(text: line.text, query: matchedWord)
                    let key = "\(pageIdx)_\(snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        fuzzyResults.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .digitalText,
                            matchedText: matchedWord,
                            snippet: snippet,
                            selection: nil,
                            normalizedRect: (line.normalizedRect.width > 0 && line.normalizedRect.height > 0) ? line.normalizedRect : nil,
                            matchRect: line.rect.isEmpty ? nil : line.rect,
                            isExact: false
                        ))
                    }
                }
            }
        }

        // 2. Match each query token ONCE against unique vocabulary words (~15k-35k words -> < 2 ms).
        var matchedWordsByToken: [String: Set<String>] = [:]
        var pageHitCounts: [Int: Int] = [:]
        for qt in normTokenTuples {
            if Task.isCancelled { return [] }
            var matchedSet = Set<String>()
            var pagesForTok = Set<Int>()
            for vocabWord in index.uniqueWords {
                if Self.isFuzzyMatchNormalized(candidateNorm: vocabWord, queryNorm: qt.norm, queryChars: qt.chars) {
                    matchedSet.insert(vocabWord)
                    if let pages = index.wordToPages[vocabWord] {
                        pagesForTok.formUnion(pages)
                    }
                }
            }
            matchedWordsByToken[qt.raw] = matchedSet
            for p in pagesForTok {
                pageHitCounts[p, default: 0] += 1
            }
        }

        let candidatePages: [Int]
        if isMultiToken {
            candidatePages = pageHitCounts.compactMap { $0.value >= minRequired ? $0.key : nil }.sorted()
        } else {
            candidatePages = pageHitCounts.keys.sorted()
        }

        // 3. Evaluate ONLY candidate pages in detail.
        for pageIdx in candidatePages {
            if Task.isCancelled { return [] }
            if (exactResults.count + fuzzyResults.count) >= maxResults { break }

            let rawText = index.rawTexts[pageIdx]
            let wordMatches = PDFSearchIndex.scanWordsWithRanges(in: rawText)
            guard !wordMatches.isEmpty else { continue }

            let existingExactRanges = exactRangesByPage[pageIdx] ?? []
            let replacedBoxes = replacedBoxesByPage[pageIdx] ?? []

            if isMultiToken {
                var tokenMatches: [String: [(range: NSRange, word: String)]] = [:]
                for wm in wordMatches {
                    for qTok in queryTokens {
                        if matchedWordsByToken[qTok]?.contains(wm.normalized) == true {
                            tokenMatches[qTok, default: []].append((wm.range, wm.word))
                        }
                    }
                }
                guard tokenMatches.keys.count >= minRequired else { continue }

                if let bestHit = Self.bestProximityAnchorMatch(
                    queryTokens: queryTokens,
                    tokenMatches: tokenMatches,
                    minRequired: minRequired
                ) {
                    let targetRange = bestHit.range
                    let overlapsExact = existingExactRanges.contains { NSIntersectionRange($0, targetRange).length > 0 }
                    if overlapsExact { continue }
                    let matchWord = bestHit.word
                    var normBox: CGRect = .zero
                    if !replacedBoxes.isEmpty {
                        normBox = (await callbacks.normalizedRects(pageIdx, [targetRange])).first ?? .zero
                        if normBox.width > 0 && normBox.height > 0, Self.isRectCovered(normBox, by: replacedBoxes) {
                            continue
                        }
                    }
                    let snippet = Self.makeSnippet(in: rawText, matchRange: targetRange)
                    let key = "\(pageIdx)_\(snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        fuzzyResults.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .digitalText,
                            matchedText: matchWord,
                            snippet: snippet,
                            selection: nil,
                            textRange: targetRange,
                            normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                            isExact: false
                        ))
                    }
                }
            } else {
                let singleQuery = queryTokens[0]
                guard let singleSet = matchedWordsByToken[singleQuery] else { continue }
                var candidateHits: [(range: NSRange, word: String)] = []
                for wm in wordMatches where singleSet.contains(wm.normalized) {
                    if existingExactRanges.contains(where: { NSIntersectionRange($0, wm.range).length > 0 }) {
                        continue
                    }
                    candidateHits.append((wm.range, wm.word))
                }
                guard !candidateHits.isEmpty else { continue }

                let normRects: [CGRect]
                if !replacedBoxes.isEmpty {
                    normRects = await callbacks.normalizedRects(pageIdx, candidateHits.map(\.range))
                } else {
                    normRects = []
                }

                for (i, hit) in candidateHits.enumerated() {
                    if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                    let normBox = (i < normRects.count) ? normRects[i] : .zero
                    if normBox.width > 0 && normBox.height > 0, Self.isRectCovered(normBox, by: replacedBoxes) {
                        continue
                    }
                    let snippet = Self.makeSnippet(in: rawText, matchRange: hit.range)
                    let key = "\(pageIdx)_\(snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        fuzzyResults.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .digitalText,
                            matchedText: hit.word,
                            snippet: snippet,
                            selection: nil,
                            textRange: hit.range,
                            normalizedRect: (normBox.width > 0 && normBox.height > 0) ? normBox : nil,
                            isExact: false
                        ))
                    }
                }
            }
        }

        // 3b. Precision healed-line fuzzy pass (only on pages whose split line edges can form a fuzzy token).
        if (exactResults.count + fuzzyResults.count) < maxResults && !index.splitEdgesByPage.isEmpty {
            for pageIdx in index.splitEdgesByPage.keys.sorted() {
                if Task.isCancelled { return [] }
                if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                guard let edges = index.splitEdgesByPage[pageIdx] else { continue }

                var hasPotentialSplitFuzzy = false
                outer: for end in edges.ends {
                    for start in edges.lowerStarts {
                        let combined = end + start
                        for qt in normTokenTuples {
                            if Self.isFuzzyMatchNormalized(candidateNorm: combined, queryNorm: qt.norm, queryChars: qt.chars) {
                                hasPotentialSplitFuzzy = true
                                break outer
                            }
                        }
                    }
                }
                guard hasPotentialSplitFuzzy else { continue }

                var existingBoxes = digitalBoxesByPage[pageIdx] ?? []
                if let pageRanges = exactRangesByPage[pageIdx], !pageRanges.isEmpty {
                    let boxes = await callbacks.normalizedRects(pageIdx, pageRanges)
                    for b in boxes where b.width > 0 && b.height > 0 {
                        existingBoxes.append(b)
                    }
                }
                let healed = await callbacks.healedFuzzy(
                    pageIdx,
                    query,
                    queryTokens,
                    isMultiToken,
                    existingBoxes,
                    maxResults - (exactResults.count + fuzzyResults.count)
                )
                for m in healed {
                    if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                    let key = "\(pageIdx)_\(m.snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        fuzzyResults.append(m)
                    }
                }
            }
        }

        // 4. Figure OCR hotspots fuzzy pass.
        if !pageHotspots.isEmpty && (exactResults.count + fuzzyResults.count) < maxResults {
            for pageIdx in pageHotspots.keys.sorted() {
                if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                guard let spots = pageHotspots[pageIdx] else { continue }
                for spot in spots where spot.kind == .text {
                    if (exactResults.count + fuzzyResults.count) >= maxResults { break }
                    guard let text = spot.text else { continue }
                    let words = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                    let hasMatch: Bool
                    if isMultiToken {
                        var matchedTokens = Set<String>()
                        for w in words {
                            for qt in normTokenTuples where !matchedTokens.contains(qt.raw) {
                                let wNorm = Self.normalize(w)
                                if Self.isFuzzyMatchNormalized(candidateNorm: wNorm, queryNorm: qt.norm, queryChars: qt.chars) {
                                    matchedTokens.insert(qt.raw)
                                }
                            }
                        }
                        hasMatch = matchedTokens.count >= minRequired
                    } else if let qt = normTokenTuples.first {
                        hasMatch = words.contains {
                            let wNorm = Self.normalize($0)
                            return Self.isFuzzyMatchNormalized(candidateNorm: wNorm, queryNorm: qt.norm, queryChars: qt.chars)
                        }
                    } else {
                        hasMatch = false
                    }
                    guard hasMatch else { continue }

                    var digitalBoxes = digitalBoxesByPage[pageIdx] ?? []
                    if let pageRanges = exactRangesByPage[pageIdx], !pageRanges.isEmpty {
                        let boxes = await callbacks.normalizedRects(pageIdx, pageRanges)
                        for b in boxes where b.width > 0 && b.height > 0 {
                            digitalBoxes.append(b)
                        }
                        exactRangesByPage[pageIdx] = nil
                        digitalBoxesByPage[pageIdx] = digitalBoxes
                    }
                    if Self.isRectCovered(spot.normalizedRect, by: digitalBoxes) {
                        continue
                    }
                    let snippet = Self.cleanOCRSnippet(text: text, query: query)
                    let key = "\(pageIdx)_\(snippet)"
                    if !seenSnippets.contains(key) {
                        seenSnippets.insert(key)
                        fuzzyResults.append(PDFSearchMatch(
                            pageIndex: pageIdx,
                            layer: .figureOCR,
                            matchedText: query,
                            snippet: snippet,
                            hotspotId: spot.id,
                            normalizedRect: spot.normalizedRect,
                            isExact: false
                        ))
                    }
                }
            }
        }

        var combined = exactResults
        combined.append(contentsOf: fuzzyResults)
        return combined
    }

    /// Selects the tightest proximity anchor match across whichever query token is present,
    /// so 3+ token fuzzy queries still succeed when `queryTokens[0]` itself is absent.
    private static func bestProximityAnchorMatch(
        queryTokens: [String],
        tokenMatches: [String: [(range: NSRange, word: String)]],
        minRequired: Int
    ) -> (range: NSRange, word: String)? {
        guard let anchorTok = queryTokens.first(where: { !(tokenMatches[$0]?.isEmpty ?? true) }),
              let anchorMatches = tokenMatches[anchorTok] else {
            return nil
        }
        let otherTokens = queryTokens.filter { $0 != anchorTok }
        let requiredOthers = max(0, minRequired - 1)
        var best: (range: NSRange, word: String)? = nil
        var minSpan = Int.max

        for m1 in anchorMatches {
            var maxDist = 0
            var nearCount = 0
            for tok in otherTokens {
                let others = tokenMatches[tok] ?? []
                if let nearest = others.min(by: {
                    abs($0.range.location - m1.range.location) < abs($1.range.location - m1.range.location)
                }) {
                    let dist = abs(nearest.range.location - m1.range.location)
                    if dist <= 400 {
                        nearCount += 1
                        maxDist = max(maxDist, dist)
                    }
                }
            }
            if nearCount >= requiredOthers && maxDist < minSpan {
                minSpan = maxDist
                best = m1
            }
        }
        return best ?? anchorMatches.first
    }
}
