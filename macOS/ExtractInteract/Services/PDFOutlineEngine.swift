//
//  PDFOutlineEngine.swift
//  ExtractInteract
//
//  Handles Table of Contents / Bookmark extraction, smart visual heuristics detection,
//  embedding outline trees into PDFKit documents, Markdown outline generation, and bulk text parsing.
//

import AppKit
import Foundation
import PDFKit
import os

nonisolated private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFOutlineEngine")

/// Associated-object key marking documents already switched to writing their live outline.
nonisolated(unsafe) private var outlineWriteMarkerKey: UInt8 = 0
/// Associated-object key marking live documents whose outline was updated without mutating the page list yet.
nonisolated(unsafe) private var needsOutlineWriteKey: UInt8 = 0

/// Not tied to the main thread. The methods that take a `PDFDocument` run on the caller's thread, which
/// must be the one that owns that document; the ones that take a URL open their own copy and run in the background.
nonisolated final class PDFOutlineEngine: Sendable {
    static let shared = PDFOutlineEngine()

    private static let numberedMajorRegex = try! NSRegularExpression(pattern: #"^[^\w\s]*\s*(\d{1,3}|[IVXLCDM]+)[\.\)]\s+[A-Za-z]"#)
    private static let numberedMajorContinuationRegex = try! NSRegularExpression(pattern: #"^[^\w\s]*\s*(\d{1,3}|[IVXLCDM]+)[\.\)]\s+"#)
    private static let numberedSubRegex = try! NSRegularExpression(pattern: #"^[^\w\s]*\s*\d+\.\d+(\.\d+)?\s+"#)
    private static let chapterRegex = try! NSRegularExpression(pattern: #"^(Chapter|Topic|Section|Lecture|Part)\s+(\d+|[IVXLCDM]+)"#, options: [.caseInsensitive])
    private static let stripLeadingNumberRegex = try! NSRegularExpression(pattern: #"^[^\w\s]*\s*(\d{1,3}|[IVXLCDM]+)[\.\)]\s*"#)

    private static func matches(_ regex: NSRegularExpression, in string: String) -> Bool {
        let range = NSRange(location: 0, length: (string as NSString).length)
        return regex.firstMatch(in: string, options: [], range: range) != nil
    }

    private static func strippingLeadingNumber(from string: String) -> String {
        let nsStr = string as NSString
        let range = NSRange(location: 0, length: nsStr.length)
        return stripLeadingNumberRegex.stringByReplacingMatches(in: string, options: [], range: range, withTemplate: "")
    }
    
    /// Extracts Table of Contents outline directly from an in-memory PDFDocument without disk I/O.
    func extractTOC(from doc: PDFDocument, title: String = "Document") -> (items: [PDFTOCItem], markdown: String) {
        var items: [PDFTOCItem] = []
        var mdLines: [String] = ["# Table of Contents: \(title)", ""]
        
        if let outlineRoot = doc.outlineRoot {
            traverseOutline(outlineRoot, level: 0, doc: doc, items: &items, mdLines: &mdLines)
        }
        
        if items.isEmpty {
            mdLines.append("*No embedded PDF bookmarks or Table of Contents outline detected in this document.*")
        }
        
        return (items, mdLines.joined(separator: "\n"))
    }
    
    /// Extracts Table of Contents outline as structured items and formatted Markdown.
    @concurrent
    func extractTOC(sourceURL: URL) async throws -> (items: [PDFTOCItem], markdown: String) {
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        return autoreleasepool {
            guard let doc = PDFDocument(url: sourceURL) else {
                return ([], "*Unable to open PDF document.*")
            }
            if doc.isLocked && !doc.unlock(withPassword: "") {
                return ([], "*PDF document is password-protected.*")
            }
            return extractTOC(from: doc, title: sourceURL.lastPathComponent)
        }
    }
    
    func traverseOutline(
        _ outline: PDFOutline,
        level: Int,
        doc: PDFDocument,
        items: inout [PDFTOCItem],
        mdLines: inout [String]
    ) {
        let count = outline.numberOfChildren
        for i in 0..<count {
            guard let child = outline.child(at: i) else { continue }
            let title = child.label ?? "Untitled Section"
            var pageNum = 1
            if let page = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page {
                let idx = doc.index(for: page)
                if idx != NSNotFound {
                    pageNum = idx + 1
                }
            }
            
            items.append(PDFTOCItem(title: title, pageNumber: pageNum, level: level))
            
            let indent = String(repeating: "  ", count: level)
            let headingPrefix = level == 0 ? "##" : (level == 1 ? "###" : "-")
            mdLines.append("\(indent)\(headingPrefix) \(title) *(Page \(pageNum))*")
            
            traverseOutline(child, level: level + 1, doc: doc, items: &items, mdLines: &mdLines)
        }
    }
    
    /// Intelligently analyzes a PDF document to detect headings and generate a Table of Contents outline.
    @concurrent
    func smartDetectTOC(sourceURL: URL) async throws -> [PDFTOCItem] {
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        guard let doc = PDFDocument(url: sourceURL) else {
            throw NSError(domain: "PDFOutlineEngine", code: 404, userInfo: [NSLocalizedDescriptionKey: "Failed to open PDF document."])
        }
        if doc.isLocked && !doc.unlock(withPassword: "") {
            throw PDFEngineError.lockedDocument(sourceURL.lastPathComponent)
        }
        return smartDetectTOC(in: doc)
    }

    /// Synchronously detects headings in an in-memory PDFDocument.
    func smartDetectTOC(in doc: PDFDocument) -> [PDFTOCItem] {
        let totalPages = doc.pageCount
        guard totalPages > 0 else { return [] }

        var landscapePages = 0
        let sampleLimit = min(totalPages, 50)
        for i in 0..<sampleLimit {
            if let p = doc.page(at: i) {
                let b = p.bounds(for: .mediaBox)
                if b.width > b.height {
                    landscapePages += 1
                }
            }
        }
        let isSlideDeck = landscapePages * 2 >= sampleLimit

        if isSlideDeck {
            return detectSlideDeckTOC(in: doc)
        } else {
            return detectDocumentTOC(in: doc)
        }
    }

    func detectSlideDeckTOC(in doc: PDFDocument) -> [PDFTOCItem] {
        var rawHeadings: [(pageNum: Int, title: String, height: CGFloat, y: CGFloat)] = []
        let totalPages = doc.pageCount

        for i in 0..<totalPages {
            guard let page = doc.page(at: i) else { continue }
            let pageBounds = page.bounds(for: .mediaBox)
            guard let sel = page.selection(for: pageBounds) else { continue }
            let lines = sel.selectionsByLine()

            var candidates: [(text: String, height: CGFloat, y: CGFloat)] = []
            for l in lines {
                let b = l.bounds(for: page)
                let s = (l.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let clean = s.filter { $0.isLetter || $0.isNumber }
                if clean.count < 3 { continue }

                if b.origin.y < pageBounds.height * 0.12 { continue }
                if s.range(of: #"^\d+$"#, options: .regularExpression) != nil { continue }

                if b.origin.y >= pageBounds.height * 0.35 {
                    candidates.append((s, b.height, b.origin.y))
                }
            }

            if let best = candidates.max(by: { $0.height < $1.height || ($0.height == $1.height && $0.y < $1.y) }) {
                var cleanTitle = best.text
                cleanTitle = cleanTitle.replacingOccurrences(of: #"^Slide \d+:\s*"#, with: "", options: .regularExpression)
                cleanTitle = cleanTitle.replacingOccurrences(of: #"^\d+\.\s*dia:\s*"#, with: "", options: .regularExpression)
                cleanTitle = cleanTitle.replacingOccurrences(of: #"^Slide \d+\s*$"#, with: "", options: .regularExpression)
                cleanTitle = cleanTitle.trimmingCharacters(in: CharacterSet(charactersIn: " :;,-–—·•|\"'\t\n"))
                if cleanTitle.count > 100 {
                    cleanTitle = String(cleanTitle.prefix(99)) + "…"
                }
                if cleanTitle.count >= 2 {
                    rawHeadings.append((pageNum: i + 1, title: cleanTitle, height: best.height, y: best.y))
                }
            }
        }

        var items: [PDFTOCItem] = []
        var lastTitle = ""
        for h in rawHeadings {
            let normalized = h.title.lowercased()
            if normalized != lastTitle.lowercased() {
                items.append(PDFTOCItem(title: h.title, pageNumber: h.pageNum, level: 0))
                lastTitle = h.title
            }
        }
        return items
    }

    func detectDocumentTOC(in doc: PDFDocument) -> [PDFTOCItem] {
        let totalPages = doc.pageCount
        guard totalPages > 0 else { return [] }
        var fontHeights: [CGFloat] = []
        let sampleLimit = min(totalPages, 25)

        for i in 0..<sampleLimit {
            guard let page = doc.page(at: i), let sel = page.selection(for: page.bounds(for: .mediaBox)) else { continue }
            for l in sel.selectionsByLine() {
                let h = l.bounds(for: page).height
                if h > 5 && h < 60 {
                    fontHeights.append(round(h * 10) / 10.0)
                }
            }
        }

        let bodyHeight: CGFloat
        if !fontHeights.isEmpty {
            fontHeights.sort()
            bodyHeight = fontHeights[fontHeights.count / 2]
        } else {
            bodyHeight = 12.0
        }

        // Detect recurring running headers and footers to eliminate false positives
        var headerFooterFrequency: [String: Int] = [:]
        let headerFooterSamplePages = min(totalPages, 30)
        for i in 0..<headerFooterSamplePages {
            guard let page = doc.page(at: i) else { continue }
            let pageBounds = page.bounds(for: .mediaBox)
            guard let sel = page.selection(for: pageBounds) else { continue }
            for l in sel.selectionsByLine() {
                let b = l.bounds(for: page)
                // Top 8% or Bottom 8%
                if b.origin.y > pageBounds.height * 0.92 || b.origin.y < pageBounds.height * 0.08 {
                    let s = (l.string ?? "")
                        .replacingOccurrences(of: "\u{FFFC}", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let clean = s.filter { $0.isLetter }
                    if clean.count >= 4 {
                        headerFooterFrequency[clean.lowercased(), default: 0] += 1
                    }
                }
            }
        }
        let runningHeaders = Set(headerFooterFrequency.filter { $0.value >= max(3, headerFooterSamplePages / 4) }.keys)

        var items: [PDFTOCItem] = []

        for p in 0..<totalPages {
            guard let page = doc.page(at: p) else { continue }
            let pageBounds = page.bounds(for: .mediaBox)
            guard let sel = page.selection(for: pageBounds) else { continue }

            let rawLines = sel.selectionsByLine().compactMap { l -> (text: String, bounds: CGRect)? in
                let s = (l.string ?? "")
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if s.isEmpty { return nil }
                return (s, l.bounds(for: page))
            }

            var joinedLines: [(text: String, bounds: CGRect)] = []
            var i = 0
            while i < rawLines.count {
                var (s, b) = rawLines[i]
                var nextIdx = i + 1
                while nextIdx < rawLines.count {
                    let next = rawLines[nextIdx]
                    let gap = abs(b.origin.y - next.bounds.origin.y)
                    let sameSize = abs(b.height - next.bounds.height) < 2.5
                    let isContinuation = next.text.prefix(1).allSatisfy { $0.isLowercase } ||
                                         s.hasSuffix("(") || s.hasSuffix(",") || s.hasSuffix("-") || s.hasSuffix("/") ||
                                         next.text.starts(with: "and ") || next.text.starts(with: "or ") || next.text.starts(with: "in ")
                    let isNewHeading = Self.matches(Self.numberedMajorContinuationRegex, in: next.text)
                    
                    if sameSize && gap < b.height * 2.2 && isContinuation && !isNewHeading {
                        s += " " + next.text
                        nextIdx += 1
                    } else {
                        break
                    }
                }
                joinedLines.append((s, b))
                i = nextIdx
            }

            var lastNormalized = ""
            for (s, b) in joinedLines {
                let clean = s.filter { $0.isLetter || $0.isNumber }
                if clean.count < 3 || clean.count > 150 { continue }

                if b.origin.y < pageBounds.height * 0.05 || b.origin.y > pageBounds.height * 0.95 { continue }

                // Check against recurring running headers/footers
                let lettersOnly = s.filter { $0.isLetter }.lowercased()
                if runningHeaders.contains(lettersOnly) { continue }

                let words = s.split(separator: " ").count
                let isNumberedMajor = Self.matches(Self.numberedMajorRegex, in: s)
                let isNumberedSub = Self.matches(Self.numberedSubRegex, in: s)
                let isChapter = Self.matches(Self.chapterRegex, in: s)
                let isHuge = b.height >= bodyHeight * 1.85
                let isProminent = b.height >= bodyHeight * 1.3

                if s.hasSuffix(".") && !isNumberedMajor && !isHuge { continue }
                if words > 16 && !isNumberedMajor && !isHuge { continue }

                if isNumberedMajor || isChapter || isHuge || isProminent || isNumberedSub {
                    let level: Int
                    if isNumberedMajor || isChapter || b.height >= bodyHeight * 1.85 {
                        level = 0
                    } else if isNumberedSub || b.height >= bodyHeight * 1.6 {
                        level = 1
                    } else if b.height >= bodyHeight * 1.4 {
                        level = 2
                    } else {
                        level = 3
                    }

                    var title = s.trimmingCharacters(in: CharacterSet(charactersIn: " :;,-–—·•|\"'\t\n"))
                    if title.count > 100 { title = String(title.prefix(99)) + "…" }

                    let norm = Self.strippingLeadingNumber(from: title.lowercased())
                    if norm == lastNormalized || (lastNormalized.count > 5 && norm.contains(lastNormalized)) { continue }
                    lastNormalized = norm

                    items.append(PDFTOCItem(title: title, pageNumber: p + 1, level: level))
                }
            }
        }

        return items
    }

    /// Detects the most prominent heading on a single page for smart `+` bookmark naming.
    func detectHeading(on page: PDFPage, pageNumber: Int) -> String? {
        let pageBounds = page.bounds(for: .mediaBox)
        guard pageBounds.height > 0, let sel = page.selection(for: pageBounds) else { return nil }

        let lines = sel.selectionsByLine().compactMap { line -> (text: String, height: CGFloat, y: CGFloat)? in
            let cleaned = (line.string ?? "")
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 3 && cleaned.count <= 110 else { return nil }
            let bounds = line.bounds(for: page)
            guard bounds.height > 4 && bounds.height < 64 else { return nil }
            if bounds.origin.y < pageBounds.height * 0.05 || bounds.origin.y > pageBounds.height * 0.96 { return nil }
            return (cleaned, bounds.height, bounds.origin.y)
        }
        guard !lines.isEmpty else { return nil }

        let sortedHeights = lines.map(\.height).sorted()
        let medianHeight = sortedHeights[sortedHeights.count / 2]

        // Prefer prominent large headings or numbered/chapter headings, nearest the top of the page
        let candidates = lines.filter { line in
            let isNumbered = Self.matches(Self.numberedMajorRegex, in: line.text) || Self.matches(Self.numberedSubRegex, in: line.text)
            let isChapter = Self.matches(Self.chapterRegex, in: line.text)
            let isLarge = line.height >= medianHeight * 1.25
            return isLarge || isNumbered || isChapter
        }
        let chosen = candidates.max { a, b in
            if abs(a.height - b.height) > 2.0 { return a.height < b.height }
            return a.y < b.y // Higher y on bottom-left PDF space means closer to top of slide
        } ?? lines.max { a, b in a.y < b.y }

        guard var title = chosen?.text.trimmingCharacters(in: CharacterSet(charactersIn: " :;,-–—·•|\"'\t\n")),
              !title.isEmpty else { return nil }
        if title.count > 85 { title = String(title.prefix(84)) + "…" }
        return title
    }

    /// Embeds a hierarchical Table of Contents into a PDF and writes it to disk.
    @concurrent
    func embedTOC(
        sourceURL: URL,
        outputURL: URL? = nil,
        items: [PDFTOCItem]
    ) async throws -> URL {
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        let targetURL = outputURL ?? sourceURL
        let targetStamp = PDFDocumentSaver.DiskStamp(of: targetURL)

        guard let srcDoc = PDFDocument(url: sourceURL) else {
            throw NSError(domain: "PDFOutlineEngine", code: 404, userInfo: [NSLocalizedDescriptionKey: "Failed to open PDF document."])
        }
        if srcDoc.isLocked && !srcDoc.unlock(withPassword: "") {
            throw PDFEngineError.lockedDocument(sourceURL.lastPathComponent)
        }

        let isProtected = srcDoc.isEncrypted || !srcDoc.allowsCopying || !srcDoc.allowsPrinting
        if isProtected,
           PDFDocumentSaver.sameFile(sourceURL, targetURL) {
            throw NSError(domain: "PDFOutlineEngine", code: 403, userInfo: [NSLocalizedDescriptionKey: "“\(sourceURL.lastPathComponent)” is protected, so the Table of Contents was not written into it. Save a copy instead."])
        }

        // The outline is set on the loaded document itself. Moving the pages into a new document
        // instead would redirect every internal link in the file to page 1.
        _ = embedTOC(in: srcDoc, items: items)

        let parentDir = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        do {
            try PDFDocumentSaver.write(srcDoc, to: targetURL, onlyIfUnchangedSince: targetStamp, removingEncryption: isProtected)
        } catch {
            throw NSError(domain: "PDFOutlineEngine", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to save PDF with embedded Table of Contents. \(error.localizedDescription)"])
        }

        return targetURL
    }

    func embedTOC(in doc: PDFDocument, items: [PDFTOCItem], prepareForFileWrite: Bool = true) -> Bool {
        let outline = buildOutlineTree(items: items, document: doc)
        doc.outlineRoot = outline
        // Keep the Spotlight-visible `HasTOC` keyword in step with the outline the document now has.
        PDFTOCMarker.sync(in: doc, items: items)
        if prepareForFileWrite {
            Self.ensureOutlineIsWritten(for: doc)
            objc_setAssociatedObject(doc, &needsOutlineWriteKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            objc_setAssociatedObject(doc, &needsOutlineWriteKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return true
    }

    static func hasPendingOutlineWrite(on doc: PDFDocument) -> Bool {
        objc_getAssociatedObject(doc, &needsOutlineWriteKey) != nil
    }

    static func clearPendingOutlineWrite(on doc: PDFDocument) {
        objc_setAssociatedObject(doc, &needsOutlineWriteKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func prepareOutlineForWriteIfNeeded(on doc: PDFDocument) {
        if objc_getAssociatedObject(doc, &needsOutlineWriteKey) != nil {
            objc_setAssociatedObject(doc, &needsOutlineWriteKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            ensureOutlineIsWritten(for: doc)
        }
    }

    /// Makes PDFKit include the document's current outline the next time it is saved.
    ///
    /// For a document loaded from a file, PDFKit writes back the outline the file came with and ignores
    /// one that was set or edited afterwards, unless the page list has changed since loading. Adding and
    /// removing an empty page once is enough to switch it to writing the live outline; it does not move
    /// or redraw anything in a PDFView showing the document. Covered by `PDFOutlineTests`.
    static func ensureOutlineIsWritten(for doc: PDFDocument) {
        guard doc.pageCount > 0, objc_getAssociatedObject(doc, &outlineWriteMarkerKey) == nil else { return }
        doc.insert(PDFPage(), at: doc.pageCount)
        doc.removePage(at: doc.pageCount - 1)
        objc_setAssociatedObject(doc, &outlineWriteMarkerKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func buildOutlineTree(items: [PDFTOCItem], document: PDFDocument) -> PDFOutline {
        let root = PDFOutline()
        var stack: [(level: Int, outline: PDFOutline)] = []

        for item in items {
            let pageIdx = max(0, min(document.pageCount - 1, item.pageNumber - 1))
            guard let page = document.page(at: pageIdx) else { continue }

            let node = PDFOutline()
            node.label = item.title
            let pageBounds = page.bounds(for: .mediaBox)
            let dest = PDFDestination(page: page, at: CGPoint(x: 0, y: pageBounds.height))
            node.destination = dest
            node.action = PDFActionGoTo(destination: dest)
            node.isOpen = (item.level <= 1)

            while let top = stack.last, top.level >= item.level {
                stack.removeLast()
            }

            if let parent = stack.last {
                parent.outline.insertChild(node, at: parent.outline.numberOfChildren)
            } else {
                root.insertChild(node, at: root.numberOfChildren)
            }

            stack.append((level: item.level, outline: node))
        }

        return root
    }

    func generateMarkdown(for items: [PDFTOCItem], title: String) -> String {
        var lines: [String] = ["# Table of Contents: \(title)", ""]
        if items.isEmpty {
            lines.append("*No Table of Contents items.*")
            return lines.joined(separator: "\n")
        }
        for item in items {
            let indent = String(repeating: "  ", count: item.level)
            let prefix: String
            switch item.level {
            case 0: prefix = "##"
            case 1: prefix = "###"
            case 2: prefix = "####"
            default: prefix = "#####"
            }
            lines.append("\(indent)\(prefix) \(item.title) *(Page \(item.pageNumber))*")
        }
        return lines.joined(separator: "\n")
    }
    
    func parseBulkTOCText(_ text: String, defaultStartPage: Int = 1) -> [PDFTOCItem] {
        var items: [PDFTOCItem] = []
        let lines = text.components(separatedBy: .newlines)
        var currentPage = max(1, defaultStartPage)
        
        for rawLine in lines {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty { continue }
            
            var level = 0
            var working = trimmedLine
            
            let leadingSpaces = rawLine.prefix(while: { $0 == " " || $0 == "\t" })
            var spaceCount = 0
            for ch in leadingSpaces {
                if ch == "\t" { spaceCount += 4 } else { spaceCount += 1 }
            }
            level = min(3, spaceCount / 4)
            
            if working.hasPrefix("####") {
                level = 3
                working = String(working.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else if working.hasPrefix("###") {
                level = 2
                working = String(working.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if working.hasPrefix("##") {
                level = 1
                working = String(working.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if working.hasPrefix("#") {
                level = 0
                working = String(working.dropFirst(1)).trimmingCharacters(in: .whitespaces)
            } else if working.hasPrefix("- ") || working.hasPrefix("* ") || working.hasPrefix("• ") {
                working = String(working.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            
            if level == 0 {
                if working.range(of: #"^\d+\.\d+\.\d+\b"#, options: .regularExpression) != nil {
                    level = 2
                } else if working.range(of: #"^\d+\.\d+\b"#, options: .regularExpression) != nil {
                    level = 1
                }
            }
            
            var detectedPage: Int? = nil
            
            if let match = working.range(of: #"\.{2,}\s*(\d+)\s*$"#, options: .regularExpression) {
                let numStr = working[match].trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                if let p = Int(numStr) {
                    detectedPage = p
                    working = String(working[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
            } else if let match = working.range(of: #"[\(\[]\s*(?:p(?:age)?\.?\s*)?(\d+)\s*[\)\]]\s*$"#, options: .regularExpression) {
                let matchedText = String(working[match])
                let digits = matchedText.filter { $0.isNumber }
                if let p = Int(digits) {
                    detectedPage = p
                    working = String(working[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
            } else if let match = working.range(of: #"[\t\-–—|:]\s*(?:p(?:age)?\.?\s*)?(\d+)\s*$"#, options: .regularExpression) {
                let matchedText = String(working[match])
                let digits = matchedText.filter { $0.isNumber }
                if let p = Int(digits) {
                    detectedPage = p
                    working = String(working[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
            } else if let match = working.range(of: #"\s{2,}(\d+)\s*$"#, options: .regularExpression) {
                let matchedText = String(working[match]).trimmingCharacters(in: .whitespaces)
                if let p = Int(matchedText) {
                    detectedPage = p
                    working = String(working[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
                }
            }
            
            let finalTitle = working.trimmingCharacters(in: CharacterSet(charactersIn: " -–—|:.\t"))
            guard !finalTitle.isEmpty else { continue }
            
            let page = detectedPage ?? currentPage
            if detectedPage != nil {
                currentPage = detectedPage!
            } else {
                currentPage += 1
            }
            
            items.append(PDFTOCItem(title: finalTitle, pageNumber: max(1, page), level: min(3, max(0, level))))
        }
        return items
    }
}
