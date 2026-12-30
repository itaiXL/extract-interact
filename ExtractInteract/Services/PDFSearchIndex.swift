//
//  PDFSearchIndex.swift
//  ExtractInteract
//
//  Fast, lock-free-read inverted text & vocabulary index for large (3,000+ page) PDFs.
//  Built off the main thread in parallel chunks and persisted with LZFSE compression in Caches.
//

import Foundation
import PDFKit

/// Immutable per-document index for exact, split-word and fuzzy queries.
nonisolated final class PDFSearchIndex: @unchecked Sendable {

    /// Line-boundary fragments for pages that contain newlines, used to detect mid-word `\n` splits
    /// (e.g. `"reprodu\nctive"`, `"speculu\nm"`) without scanning normal wrapped paragraphs.
    struct SplitPageEdges: Sendable {
        let ends: [String]
        let lowerStarts: [String]
        let collapsedFolded: String
    }

    // Keep the source classification on immutable snapshots, including incremental updates.
    let isProtected: Bool
    let pageCount: Int
    let rawTexts: [String]
    /// Case- and diacritic-folded text per page with whitespace runs normalized to a single ASCII space.
    let foldedTexts: [String]
    private let foldedIsASCII: [Bool]
    let pageUTF16Lengths: [Int]
    let hasNewline: [Bool]
    let uniqueWords: [String]
    let wordToPages: [String: [Int]]
    let splitEdgesByPage: [Int: SplitPageEdges]

    static let cacheVersion = 2

    static var defaultCacheFolder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ExtractInteract/TextIndex", isDirectory: true)
    }

    convenience init(rawTexts: [String]) {
        self.init(rawTexts: rawTexts, checkCancellation: {})
    }

    // The full fold can outlive extraction by seconds on dense collections.
    // Discard a cancelled build as a whole, including on a cache hit.
    private init(rawTexts: [String], isProtected: Bool = false, checkCancellation: () throws -> Void) rethrows {
        self.isProtected = isProtected
        self.pageCount = rawTexts.count
        self.rawTexts = rawTexts

        var folded: [String] = []
        folded.reserveCapacity(rawTexts.count)
        var lengths: [Int] = []
        lengths.reserveCapacity(rawTexts.count)
        var newlines: [Bool] = []
        newlines.reserveCapacity(rawTexts.count)
        var wordPages: [String: [Int]] = [:]
        var splitEdges: [Int: SplitPageEdges] = [:]

        for pageIdx in 0..<rawTexts.count {
            try checkCancellation()
            let raw = rawTexts[pageIdx]
            lengths.append(raw.utf16.count)
            let containsNL = raw.contains("\n") || raw.contains("\r")
            newlines.append(containsNL)

            let rawFolded = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let normalizedFolded = Self.collapseWhitespace(rawFolded)
            folded.append(normalizedFolded)

            var seenOnPage = Set<String>()
            Self.forEachNormalizedWord(in: rawFolded) { word in
                if seenOnPage.insert(word).inserted {
                    wordPages[word, default: []].append(pageIdx)
                }
            }

            if containsNL && Self.hasLowercaseLineStart(raw) {
                let edges = Self.extractSplitEdges(fromRaw: raw)
                if !edges.lowerStarts.isEmpty && !edges.ends.isEmpty {
                    splitEdges[pageIdx] = edges
                }
            }
        }

        self.foldedTexts = folded
        self.foldedIsASCII = folded.map { $0.utf8.count == $0.utf16.count }
        self.pageUTF16Lengths = lengths
        self.hasNewline = newlines
        self.wordToPages = wordPages
        self.uniqueWords = Array(wordPages.keys)
        self.splitEdgesByPage = splitEdges
    }

    func updating(pages updated: [Int: String]) -> PDFSearchIndex {
        let changed = updated.filter { rawTexts.indices.contains($0.key) &&
            !rawTexts[$0.key].utf8.elementsEqual($0.value.utf8) }
        guard !changed.isEmpty else { return self }
        if changed.count > 64 {
            var next = rawTexts
            for (page, text) in changed { next[page] = text }
            return PDFSearchIndex(rawTexts: next, isProtected: isProtected, checkCancellation: {})
        }
        return PDFSearchIndex(replacing: changed, in: self)
    }

    /// Preserve immutable snapshots for outstanding queries. Only tokenize changed
    /// pages, and modify sorted postings for words that entered or left a page.
    private init(replacing changed: [Int: String], in prior: PDFSearchIndex) {
        isProtected = prior.isProtected
        var raw = prior.rawTexts, folded = prior.foldedTexts
        var ascii = prior.foldedIsASCII
        var lengths = prior.pageUTF16Lengths, breaks = prior.hasNewline
        var edges = prior.splitEdgesByPage, postings = prior.wordToPages
        for (page, text) in changed {
            let replacement = PDFSearchIndex(rawTexts: [text])
            var oldWords = Set<String>()
            let old = raw[page].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            Self.forEachNormalizedWord(in: old) { oldWords.insert($0) }
            let newWords = Set(replacement.uniqueWords)
            for word in oldWords.subtracting(newWords) {
                postings[word]?.removeAll { $0 == page }
                if postings[word]?.isEmpty == true { postings[word] = nil }
            }
            for word in newWords.subtracting(oldWords) {
                var pages = postings[word] ?? []
                pages.insert(page, at: pages.firstIndex(where: { $0 > page }) ?? pages.count)
                postings[word] = pages
            }
            raw[page] = text
            folded[page] = replacement.foldedTexts[0]
            ascii[page] = replacement.foldedIsASCII[0]
            lengths[page] = replacement.pageUTF16Lengths[0]
            breaks[page] = replacement.hasNewline[0]
            edges[page] = replacement.splitEdgesByPage[0]
        }
        pageCount = raw.count
        rawTexts = raw
        foldedTexts = folded
        foldedIsASCII = ascii
        pageUTF16Lengths = lengths
        hasNewline = breaks
        splitEdgesByPage = edges
        wordToPages = postings
        uniqueWords = Array(postings.keys)
    }

    /// For ASCII-only folded pages a literal byte prefilter has identical semantics.
    /// Keep the Unicode path for canonical equivalence and derive all hit ranges
    /// from the original NSString regardless of the prefilter.
    func containsFolded(_ query: String, on page: Int) -> Bool {
        let text = foldedTexts[page]
        if foldedIsASCII[page], !query.isEmpty, query.utf8.count == query.utf16.count {
            if query.utf8.count > text.utf8.count { return false }
            let result = text.utf8.withContiguousStorageIfAvailable { haystack in
                query.utf8.withContiguousStorageIfAvailable { needle in
                    memmem(haystack.baseAddress!, haystack.count, needle.baseAddress!, needle.count) != nil
                }
            }
            if let answer = result ?? nil { return answer }
        }
        return text.contains(query)
    }

    // MARK: - Parallel Builder & LZFSE Disk Cache

    static func diskIdentity(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int64) ?? 0
        let file = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "v\(cacheVersion)|\(url.standardizedFileURL.path)|\(modified)|\(size)|\(file)"
    }

    static func cacheFile(forIdentity identity: String, in folder: URL) -> URL {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in identity.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return folder.appendingPathComponent("\(String(hash, radix: 16)).idx")
    }

    static func loadFromCache(url: URL, cacheFolder: URL?) -> PDFSearchIndex? {
        guard cacheFolder != nil, PDFDocument(url: url)?.isEncrypted == false else { return nil }
        guard let texts = cachedTexts(url: url, cacheFolder: cacheFolder) else { return nil }
        return try? PDFSearchIndex(rawTexts: texts, checkCancellation: Task.checkCancellation)
    }

    private static func cachedTexts(url: URL, cacheFolder: URL?) -> [String]? {
        guard let cacheFolder,
              let identity = diskIdentity(for: url) else { return nil }
        let file = cacheFile(forIdentity: identity, in: cacheFolder)
        guard let compressed = try? Data(contentsOf: file) else { return nil }
        guard let decompressed = try? (compressed as NSData).decompressed(using: .lzfse) as Data else { return nil }
        guard !Task.isCancelled else { return nil }
        return try? PropertyListDecoder().decode([String].self, from: decompressed)
    }

    func saveToCache(url: URL, expectedIdentity: String, cacheFolder: URL?) {
        guard !isProtected, let cacheFolder,
              Self.diskIdentity(for: url) == expectedIdentity,
              PDFDocument(url: url)?.isEncrypted == false else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let encoded = try? encoder.encode(rawTexts),
              let compressed = try? (encoded as NSData).compressed(using: .lzfse) as Data else { return }
        // Re-verify file identity before committing to Caches.
        guard Self.diskIdentity(for: url) == expectedIdentity else { return }
        try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let file = Self.cacheFile(forIdentity: expectedIdentity, in: cacheFolder)
        try? compressed.write(to: file, options: .atomic)
    }

    @concurrent
    static func build(
        url: URL,
        password: String?,
        cacheFolder: URL? = defaultCacheFolder,
        progress: (@Sendable (Int) async -> Void)? = nil
    ) async -> PDFSearchIndex? {
        guard !Task.isCancelled else { return nil }
        let expectedIdentity = diskIdentity(for: url)
        guard let firstDoc = PDFDocument(url: url) else { return nil }
        let permitDiskCache = !firstDoc.isEncrypted
        if firstDoc.isLocked {
            _ = firstDoc.unlock(withPassword: password ?? "")
        }
        guard !firstDoc.isLocked else { return nil }
        let total = firstDoc.pageCount
        guard total > 0 else { return PDFSearchIndex(rawTexts: [], isProtected: !permitDiskCache, checkCancellation: {}) }
        let texts = permitDiskCache && expectedIdentity != nil ? cachedTexts(url: url, cacheFolder: cacheFolder) : nil
        let fromDisk = texts?.count == total
        guard !Task.isCancelled, expectedIdentity == diskIdentity(for: url) else { return nil }

        // Keep a bounded set of private readers. The validation reader supplies
        // the first batch on this task. Only value data crosses the task boundary.
        let workers = total <= 300 ? 1 : min(4, max(2, total / 400))
        let batchSize = min(96, (total + workers - 1) / workers)
        let firstRange = 0..<min(batchSize, total)
        let initial: [String]
        if fromDisk, let texts {
            initial = Array(texts[firstRange])
        } else {
            guard let extracted = autoreleasepool(invoking: { extract(firstDoc, pages: firstRange) }) else { return nil }
            initial = extracted
        }

        // Both a cache hit and a fresh extraction need folding, tokenization
        // and split-word analysis. Do that work in parallel, then merge in
        // page order so the postings stay sorted regardless of completion order.
        let ranges = stride(from: 0, to: total, by: batchSize).map { $0..<min(total, $0 + batchSize) }
        let parts = await withTaskGroup(of: (Int, PDFSearchIndex?).self) { group in
            var next = 0, completed = 0
            var ready = [PDFSearchIndex?](repeating: nil, count: ranges.count)
            for readyCount in ranges.indices {
                while next < ranges.count && next < workers + readyCount {
                    let slot = next, range = ranges[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (slot, nil) }
                        let raw: [String]?
                        if slot == 0 {
                            raw = initial
                        } else if fromDisk, let texts {
                            raw = Array(texts[range])
                        } else {
                            raw = autoreleasepool {
                                guard let doc = PDFDocument(url: url) else { return nil }
                                if doc.isLocked { _ = doc.unlock(withPassword: password ?? "") }
                                guard !doc.isLocked, doc.pageCount == total,
                                      doc.isEncrypted == !permitDiskCache else { return nil }
                                return extract(doc, pages: range)
                            }
                        }
                        guard let raw else { return (slot, nil) }
                        return (slot, try? PDFSearchIndex(rawTexts: raw, isProtected: !permitDiskCache,
                                                         checkCancellation: Task.checkCancellation))
                    }
                }
                guard let (slot, part) = await group.next(), let part, !Task.isCancelled else {
                    group.cancelAll()
                    return [PDFSearchIndex]()
                }
                ready[slot] = part
                completed += part.pageCount
                if completed < total { await progress?(completed * 100 / total) }
            }
            return ready.compactMap { $0 }
        }
        guard parts.count == ranges.count, !Task.isCancelled,
              let index = parts.count == 1 ? parts.first : try? PDFSearchIndex(merging: parts),
              !Task.isCancelled, expectedIdentity == diskIdentity(for: url) else { return nil }
        if fromDisk { return index }
        if permitDiskCache, let expectedIdentity, let cacheFolder {
            Task.detached(priority: .utility) {
                index.saveToCache(url: url, expectedIdentity: expectedIdentity, cacheFolder: cacheFolder)
            }
        }
        return index
    }

    private static func extract(_ doc: PDFDocument, pages: Range<Int>) -> [String]? {
        var texts: [String] = []
        texts.reserveCapacity(pages.count)
        for idx in pages {
            guard !Task.isCancelled, let page = doc.page(at: idx) else { return nil }
            texts.append(page.string ?? "")
        }
        return texts
    }

    private init(merging parts: [PDFSearchIndex]) throws {
        isProtected = parts[0].isProtected
        pageCount = parts.reduce(0) { $0 + $1.pageCount }
        var postings: [String: [Int]] = [:], edges: [Int: SplitPageEdges] = [:]
        var offset = 0
        for part in parts {
            try Task.checkCancellation()
            for (word, pages) in part.wordToPages {
                postings[word, default: []].append(contentsOf: pages.map { $0 + offset })
            }
            for (page, edge) in part.splitEdgesByPage { edges[page + offset] = edge }
            offset += part.pageCount
        }
        rawTexts = parts.flatMap(\.rawTexts)
        foldedTexts = parts.flatMap(\.foldedTexts)
        foldedIsASCII = parts.flatMap(\.foldedIsASCII)
        pageUTF16Lengths = parts.flatMap(\.pageUTF16Lengths)
        hasNewline = parts.flatMap(\.hasNewline)
        splitEdgesByPage = edges
        wordToPages = postings
        uniqueWords = Array(postings.keys)
    }

    // MARK: - Fast Tokenization & Split-Word Detection

    private static func isCoreWordScalar(_ scalar: UnicodeScalar) -> Bool {
        let props = scalar.properties
        return props.isAlphabetic
            || props.numericType == .decimal
            || scalar == "_"
            || props.generalCategory == .nonspacingMark
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        isCoreWordScalar(scalar) || scalar == "'" || scalar == "-"
    }

    /// Scans `foldedText` for word tokens matching `\b[\w'-]+\b` without regex overhead.
    static func forEachNormalizedWord(in foldedText: String, _ body: (String) -> Void) {
        let scalars = foldedText.unicodeScalars
        var i = scalars.startIndex
        let end = scalars.endIndex

        while i < end {
            while i < end && !isCoreWordScalar(scalars[i]) {
                i = scalars.index(after: i)
            }
            guard i < end else { break }
            let start = i
            var lastCoreEnd = scalars.index(after: i)
            i = lastCoreEnd
            while i < end && isWordScalar(scalars[i]) {
                if isCoreWordScalar(scalars[i]) {
                    lastCoreEnd = scalars.index(after: i)
                }
                i = scalars.index(after: i)
            }
            let token = String(scalars[start..<lastCoreEnd])
            if !token.isEmpty {
                body(token)
            }
        }
    }

    /// Scans `rawText` and returns normalized tokens along with their exact UTF-16 `NSRange`.
    static func scanWordsWithRanges(in rawText: String) -> [(word: String, normalized: String, range: NSRange)] {
        var results: [(word: String, normalized: String, range: NSRange)] = []
        let scalars = rawText.unicodeScalars
        var i = scalars.startIndex
        let end = scalars.endIndex
        var utf16Pos = 0

        while i < end {
            while i < end && !isCoreWordScalar(scalars[i]) {
                utf16Pos += scalars[i].utf16.count
                i = scalars.index(after: i)
            }
            guard i < end else { break }
            let start = i
            let startUTF16 = utf16Pos
            var lastCoreEnd = scalars.index(after: i)
            var lastCoreUTF16 = startUTF16 + scalars[i].utf16.count
            utf16Pos = lastCoreUTF16
            i = lastCoreEnd

            while i < end && isWordScalar(scalars[i]) {
                utf16Pos += scalars[i].utf16.count
                let nextIdx = scalars.index(after: i)
                if isCoreWordScalar(scalars[i]) {
                    lastCoreEnd = nextIdx
                    lastCoreUTF16 = utf16Pos
                }
                i = nextIdx
            }

            let len = lastCoreUTF16 - startUTF16
            if len > 0 {
                let rawWord = String(scalars[start..<lastCoreEnd])
                let norm = rawWord.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                results.append((rawWord, norm, NSRange(location: startUTF16, length: len)))
            }
        }
        return results
    }

    static func collapseWhitespace(_ str: String) -> String {
        var out = ""
        out.reserveCapacity(str.count)
        var inSpace = false
        for scalar in str.unicodeScalars {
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
        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    private static func hasLowercaseLineStart(_ raw: String) -> Bool {
        var atStart = true
        for scalar in raw.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) {
                atStart = true
            } else if atStart && !CharacterSet.whitespaces.contains(scalar) {
                if scalar.properties.isLowercase { return true }
                atStart = false
            }
        }
        return false
    }

    private static func extractSplitEdges(fromRaw raw: String) -> SplitPageEdges {
        var ends: [String] = []
        var lowerStarts: [String] = []
        var collapsed = ""
        collapsed.reserveCapacity(raw.count)

        let lines = raw.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let foldedTrimmed = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            for scalar in foldedTrimmed.unicodeScalars where !CharacterSet.whitespaces.contains(scalar) {
                collapsed.unicodeScalars.append(scalar)
            }
            if let lastToken = foldedTrimmed.split(whereSeparator: \.isWhitespace).last {
                let s = String(lastToken)
                if let lastChar = s.last, lastChar.isLetter {
                    ends.append(s)
                }
            }
            if let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first,
               let firstScalar = firstToken.unicodeScalars.first,
               firstScalar.properties.isLowercase {
                let foldedFirst = String(firstToken).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                lowerStarts.append(foldedFirst)
            }
        }
        return SplitPageEdges(
            ends: Array(Set(ends)),
            lowerStarts: Array(Set(lowerStarts)),
            collapsedFolded: collapsed
        )
    }

    /// Returns `true` if `pageIndex` has a plausible mid-word `\n` split matching `foldedQueryNoSpaces`.
    func pageMayHaveExactSplitMatch(at pageIndex: Int, foldedQueryNoSpaces: String) -> Bool {
        guard let edges = splitEdgesByPage[pageIndex] else { return false }
        if edges.collapsedFolded.contains(foldedQueryNoSpaces) {
            return true
        }
        guard foldedQueryNoSpaces.count >= 4 else { return false }
        let qChars = Array(foldedQueryNoSpaces)
        let n = qChars.count
        for split in 2...(n - 1) {
            let left = String(qChars[0..<split])
            let right = String(qChars[split..<n])
            if edges.ends.contains(where: { $0.hasSuffix(left) })
                && edges.lowerStarts.contains(where: { $0.hasPrefix(right) }) {
                return true
            }
        }
        return false
    }
}
