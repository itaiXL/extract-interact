//
//  PDFSlideLayoutEngine.swift
//  ExtractInteract
//
//  Unified native slide layout engine:
//  - Automatic multi-slide handout detection & de-gridding (e.g. 6-up 3×2 lecture handouts to 1-up)
//  - Multi-page vector frame & image box clustering with ink-band fallback
//  - Reading order detection & partial final-page empty slot filtering
//  - Pure vector de-gridding with strict clipping (zero rasterization, 100% layer preservation)
//  - Cornell note lines, slide frames, slide numbering, and outline bookmark re-mapping
//

import AppKit
import Foundation
import CoreGraphics
import CoreText
import PDFKit
import os

nonisolated private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFSlideLayoutEngine")

// MARK: - Slide Tile & Detection Models

nonisolated struct SlideTile: Sendable, Equatable {
    let pageIndex: Int // 1-based page index in source CGPDFDocument
    let rectInPage: CGRect // In native bottom-left Quartz page coordinates
    
    init(pageIndex: Int, rectInPage: CGRect) {
        self.pageIndex = pageIndex
        self.rectInPage = rectInPage
    }
}

nonisolated struct HandoutDetectionResult: Sendable {
    let isMultiSlideHandout: Bool
    let rows: Int
    let columns: Int
    let detectedGridPerPage: Int
    let totalDetectedSlides: Int
    let slideTiles: [SlideTile]
    let isRowMajor: Bool
    let summary: String
    
    init(
        isMultiSlideHandout: Bool,
        rows: Int,
        columns: Int,
        detectedGridPerPage: Int,
        totalDetectedSlides: Int,
        slideTiles: [SlideTile],
        isRowMajor: Bool,
        summary: String
    ) {
        self.isMultiSlideHandout = isMultiSlideHandout
        self.rows = rows
        self.columns = columns
        self.detectedGridPerPage = detectedGridPerPage
        self.totalDetectedSlides = totalDetectedSlides
        self.slideTiles = slideTiles
        self.isRowMajor = isRowMajor
        self.summary = summary
    }
}

// MARK: - PDF Content Stream Vector Scanner for Slide Frame Detection

nonisolated private final class SlideVectorScanner: @unchecked Sendable {
    var ctmStack: [CGAffineTransform] = []
    var currentCTM: CGAffineTransform = .identity
    var detectedRects: [CGRect] = []
    var currentPath: [CGPoint] = []
    var currentResourcesStack: [CGPDFDictionaryRef] = []
    var currentStreamStack: [CGPDFContentStreamRef] = []
    var formRecursionDepth: Int = 0
    
    private static let operatorTable: CGPDFOperatorTableRef = {
        let table = CGPDFOperatorTableCreate()!
        
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            s.ctmStack.append(s.currentCTM)
        }
        
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            if let prev = s.ctmStack.popLast() { s.currentCTM = prev }
        }
        
        CGPDFOperatorTableSetCallback(table, "cm") { sc, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            var a: CGPDFReal = 0, b: CGPDFReal = 0, c: CGPDFReal = 0, d: CGPDFReal = 0, tx: CGPDFReal = 0, ty: CGPDFReal = 0
            if CGPDFScannerPopNumber(sc, &ty), CGPDFScannerPopNumber(sc, &tx),
               CGPDFScannerPopNumber(sc, &d), CGPDFScannerPopNumber(sc, &c),
               CGPDFScannerPopNumber(sc, &b), CGPDFScannerPopNumber(sc, &a) {
                let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
                s.currentCTM = m.concatenating(s.currentCTM)
            }
        }
        
        CGPDFOperatorTableSetCallback(table, "re") { sc, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0, w: CGPDFReal = 0, h: CGPDFReal = 0
            if CGPDFScannerPopNumber(sc, &h), CGPDFScannerPopNumber(sc, &w),
               CGPDFScannerPopNumber(sc, &y), CGPDFScannerPopNumber(sc, &x) {
                let rect = CGRect(x: x, y: y, width: w, height: h).applying(s.currentCTM).standardized
                s.detectedRects.append(rect)
            }
        }

        CGPDFOperatorTableSetCallback(table, "m") { sc, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0
            if CGPDFScannerPopNumber(sc, &y), CGPDFScannerPopNumber(sc, &x) {
                s.currentPath = [CGPoint(x: x, y: y).applying(s.currentCTM)]
            }
        }

        CGPDFOperatorTableSetCallback(table, "l") { sc, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0
            if CGPDFScannerPopNumber(sc, &y), CGPDFScannerPopNumber(sc, &x) {
                s.currentPath.append(CGPoint(x: x, y: y).applying(s.currentCTM))
            }
        }

        let pathEndCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            if s.currentPath.count >= 4 && s.currentPath.count <= 6 {
                let xs = s.currentPath.map { $0.x }
                let ys = s.currentPath.map { $0.y }
                if let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() {
                    let w = maxX - minX
                    let h = maxY - minY
                    if w > 50 && h > 50 {
                        s.detectedRects.append(CGRect(x: minX, y: minY, width: w, height: h))
                    }
                }
            }
            s.currentPath.removeAll()
        }

        CGPDFOperatorTableSetCallback(table, "S", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "s", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "f", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "F", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "b", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "B", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "W", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "W*", pathEndCallback)
        CGPDFOperatorTableSetCallback(table, "n") { _, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            s.currentPath.removeAll()
        }
        
        CGPDFOperatorTableSetCallback(table, "Do") { sc, info in
            guard let info = info else { return }
            let s = Unmanaged<SlideVectorScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<CChar>?
            if CGPDFScannerPopName(sc, &namePtr), let name = namePtr {
                let nameStr = String(cString: name)
                s.handleDo(name: nameStr)
            }
        }
        
        return table
    }()
    
    func handleDo(name: String) {
        var resolvedStream: CGPDFStreamRef?
        var resolvedOwnerResources: CGPDFDictionaryRef?
        for resDict in currentResourcesStack.reversed() {
            var xobjs: CGPDFDictionaryRef?
            var candidate: CGPDFStreamRef?
            if CGPDFDictionaryGetDictionary(resDict, "XObject", &xobjs),
               let xd = xobjs,
               CGPDFDictionaryGetStream(xd, name, &candidate),
               let stream = candidate {
                resolvedStream = stream
                resolvedOwnerResources = resDict
                break
            }
        }
        guard let stream = resolvedStream, let resDict = resolvedOwnerResources else {
            let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1).applying(currentCTM).standardized
            if unitRect.width > 50 && unitRect.height > 50 {
                detectedRects.append(unitRect)
            }
            return
        }
        guard let sDict = CGPDFStreamGetDictionary(stream) else { return }
        
        var subtypeStr: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(sDict, "Subtype", &subtypeStr), let st = subtypeStr else { return }
        let subtype = String(cString: st)
        
        if subtype == "Image" {
            let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                .applying(currentCTM)
                .standardized
            if unitRect.width > 50 && unitRect.height > 50 {
                detectedRects.append(unitRect)
            }
        } else if subtype == "Form" {
            guard formRecursionDepth < 5 else { return }
            guard let parentStream = currentStreamStack.last else { return }
            formRecursionDepth += 1
            defer { formRecursionDepth -= 1 }
            
            let savedCTM = currentCTM
            let savedCTMStackCount = ctmStack.count
            let savedResourcesCount = currentResourcesStack.count
            
            var formRes: CGPDFDictionaryRef?
            let nestedRes: CGPDFDictionaryRef
            if CGPDFDictionaryGetDictionary(sDict, "Resources", &formRes), let fr = formRes {
                nestedRes = fr
            } else {
                nestedRes = resDict
            }
            
            ctmStack.append(currentCTM)
            currentResourcesStack.append(nestedRes)
            
            var matrixArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(sDict, "Matrix", &matrixArr), let mArr = matrixArr, CGPDFArrayGetCount(mArr) == 6 {
                var vals = [CGPDFReal](repeating: 0, count: 6)
                var ok = true
                for i in 0..<6 {
                    if !CGPDFArrayGetNumber(mArr, i, &vals[i]) { ok = false; break }
                }
                if ok {
                    let formMatrix = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
                    currentCTM = formMatrix.concatenating(currentCTM)
                }
            }
            
            var bboxArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(sDict, "BBox", &bboxArr), let bArr = bboxArr, CGPDFArrayGetCount(bArr) == 4 {
                var v0: CGPDFReal = 0, v1: CGPDFReal = 0, v2: CGPDFReal = 0, v3: CGPDFReal = 0
                if CGPDFArrayGetNumber(bArr, 0, &v0),
                   CGPDFArrayGetNumber(bArr, 1, &v1),
                   CGPDFArrayGetNumber(bArr, 2, &v2),
                   CGPDFArrayGetNumber(bArr, 3, &v3) {
                    let formBBox = CGRect(x: v0, y: v1, width: v2 - v0, height: v3 - v1).applying(currentCTM).standardized
                    if formBBox.width > 50 && formBBox.height > 50 {
                        detectedRects.append(formBBox)
                    }
                }
            }
            
            let formStream = CGPDFContentStreamCreateWithStream(stream, nestedRes, parentStream)
            currentStreamStack.append(formStream)
            let formScanner = CGPDFScannerCreate(formStream, Self.operatorTable, Unmanaged.passUnretained(self).toOpaque())
            CGPDFScannerScan(formScanner)
            CGPDFScannerRelease(formScanner)
            currentStreamStack.removeLast()
            CGPDFContentStreamRelease(formStream)
            
            while ctmStack.count > savedCTMStackCount {
                currentCTM = ctmStack.removeLast()
            }
            currentCTM = savedCTM
            while currentResourcesStack.count > savedResourcesCount {
                currentResourcesStack.removeLast()
            }
        }
    }
    
    func scanPage(_ page: CGPDFPage) {
        currentCTM = .identity
        ctmStack.removeAll()
        detectedRects.removeAll()
        currentPath.removeAll()
        currentResourcesStack.removeAll()
        currentStreamStack.removeAll()
        formRecursionDepth = 0

        // An annotation-only page can be visible without a page content stream.
        // There are no slide frames to scan in that case.
        var contents: CGPDFObjectRef?
        guard let dictionary = page.dictionary,
              CGPDFDictionaryGetObject(dictionary, "Contents", &contents) else { return }

        var pageRes: CGPDFDictionaryRef?
        if let dict = page.dictionary {
            if CGPDFDictionaryGetDictionary(dict, "Resources", &pageRes), let pr = pageRes {
                currentResourcesStack.append(pr)
            } else {
                var current = dict
                var parent: CGPDFDictionaryRef?
                while CGPDFDictionaryGetDictionary(current, "Parent", &parent), let p = parent {
                    if CGPDFDictionaryGetDictionary(p, "Resources", &pageRes), let pr = pageRes {
                        currentResourcesStack.append(pr)
                        break
                    }
                    current = p
                }
            }
        }
        
        let stream = CGPDFContentStreamCreateWithPage(page)
        currentStreamStack.append(stream)
        let scanner = CGPDFScannerCreate(stream, Self.operatorTable, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        currentStreamStack.removeLast()
        CGPDFContentStreamRelease(stream)
    }
}

// MARK: - Master PDFSlideLayoutEngine

/// Not tied to the main thread. `detectHandoutGrid(in:pdfDoc:)` runs on the caller's thread, which must own
/// the documents passed in; the URL entry points open their own copies and run in the background.
nonisolated final class PDFSlideLayoutEngine: Sendable {
    static let shared = PDFSlideLayoutEngine()
    
    // MARK: - 1. High-Level Public API
    
    /// Analyzes a PDF document at `sourceURL` to detect whether it is an N-Up handout or standard deck.
    @concurrent
    func detectHandoutGrid(sourceURL: URL, password: String? = nil) async throws -> HandoutDetectionResult {
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        guard let srcDoc = CGPDFDocument(sourceURL as CFURL) else {
            throw PDFEngineError.unreadableDocument("Cannot open source PDF for handout grid detection.")
        }
        if srcDoc.isEncrypted && !srcDoc.isUnlocked {
            _ = srcDoc.unlockWithPassword(password ?? "")
            guard srcDoc.isUnlocked else {
                throw PDFEngineError.lockedDocument(sourceURL.lastPathComponent)
            }
        }
        let pdfDoc = PDFDocument(url: sourceURL)
        if let pdfDoc, pdfDoc.isLocked {
            _ = pdfDoc.unlock(withPassword: password ?? "")
        }
        return detectHandoutGrid(in: srcDoc, pdfDoc: pdfDoc)
    }
    
    /// Synchronously detects whether `srcDoc` is an N-Up handout (e.g. 6-up 3×2, 2×1, 2×2, 4×2).
    func detectHandoutGrid(in srcDoc: CGPDFDocument, pdfDoc: PDFDocument? = nil) -> HandoutDetectionResult {
        let totalPages = srcDoc.numberOfPages
        guard totalPages > 0 else {
            return HandoutDetectionResult(
                isMultiSlideHandout: false, rows: 1, columns: 1,
                detectedGridPerPage: 1, totalDetectedSlides: 0,
                slideTiles: [], isRowMajor: true, summary: "Empty PDF document"
            )
        }
        
        // Sample up to 6 spread pages
        let samplePages = Self.spread(Array(1...totalPages), count: min(6, totalPages))
        
        // Stage A: Vector Frame & Box Clustering
        var candidateGridCells: [CGRect] = []
        var detectedRows = 1
        var detectedCols = 1
        
        let scanner = SlideVectorScanner()
        var perPageRects: [[CGRect]] = []
        
        for pageNum in samplePages {
            guard let page = srcDoc.page(at: pageNum) else { continue }
            let mediaBox = page.getBoxRect(.mediaBox)
            let rotation = Int(page.rotationAngle)
            scanner.scanPage(page)
            
            // Filter candidate slide boxes (support 1-col 1-up/2-up/3-up and multi-up handouts)
            let isRotated = (rotation == 90 || rotation == 270)
            let visPageW = isRotated ? mediaBox.height : mediaBox.width
            let visPageH = isRotated ? mediaBox.width : mediaBox.height
            
            let valid = scanner.detectedRects.filter { r in
                let visW = isRotated ? r.height : r.width
                let visH = isRotated ? r.width : r.height
                let wFrac = visW / visPageW
                let hFrac = visH / visPageH
                let areaFrac = wFrac * hFrac
                let aspect = visW / max(1.0, visH)
                let isNotFullPage = (wFrac <= 0.95 || hFrac <= 0.92)
                return wFrac >= 0.15 && wFrac <= 0.96 &&
                       hFrac >= 0.10 && hFrac <= 0.96 &&
                       areaFrac >= 0.03 && areaFrac <= 0.85 &&
                       isNotFullPage &&
                       aspect >= 1.15 && aspect <= 1.95 &&
                       mediaBox.contains(r.insetBy(dx: -2.0, dy: -2.0))
            }
            if !valid.isEmpty {
                perPageRects.append(valid)
            }
        }
        
        if !perPageRects.isEmpty {
            // Find common width & height cluster across pages
            let allRects = perPageRects.flatMap { $0 }
            if let bestSize = Self.findDominantBoxSize(in: allRects) {
                // Group rectangles matching bestSize on the sampled pages
                var gridCandidates: [CGRect] = []
                for r in allRects {
                    let wDiff = abs(r.width - bestSize.width) / bestSize.width
                    let hDiff = abs(r.height - bestSize.height) / bestSize.height
                    if wDiff < 0.04 && hDiff < 0.04 {
                        gridCandidates.append(r)
                    }
                }
                
                // Cluster unique X and Y centers
                let xCenters = Self.clusterCoordinates(gridCandidates.map { $0.midX }, tolerance: 14.0)
                let yCenters = Self.clusterCoordinates(gridCandidates.map { $0.midY }, tolerance: 14.0)
                
                if (xCenters.count >= 2 || yCenters.count >= 2) && (xCenters.count * yCenters.count >= 2) {
                    detectedCols = xCenters.count
                    detectedRows = yCenters.count
                    
                    // Sort rows descending (top-to-bottom in bottom-left Quartz coords)
                    let sortedY = yCenters.sorted(by: >)
                    // Sort columns ascending (left-to-right)
                    let sortedX = xCenters.sorted(by: <)
                    
                    for cy in sortedY {
                        for cx in sortedX {
                            let cell = CGRect(
                                x: cx - bestSize.width / 2.0,
                                y: cy - bestSize.height / 2.0,
                                width: bestSize.width,
                                height: bestSize.height
                            )
                            // Inset by 1.0 pt to trim vector border stroke cleanly
                            candidateGridCells.append(cell.insetBy(dx: 1.0, dy: 1.0))
                        }
                    }
                } else if xCenters.count == 1 && yCenters.count == 1 && gridCandidates.count >= min(2, samplePages.count) {
                    // Single slide handout / notes page (1-up portrait A4/letter handout with white borders/notes)
                    if let firstPage = srcDoc.page(at: samplePages.first ?? 1) {
                        let firstMediaBox = firstPage.getBoxRect(.mediaBox)
                        let rot = Int(firstPage.rotationAngle)
                        let isRot = (rot == 90 || rot == 270)
                        let visPageW = isRot ? firstMediaBox.height : firstMediaBox.width
                        let visPageH = isRot ? firstMediaBox.width : firstMediaBox.height
                        let visSlideW = isRot ? bestSize.height : bestSize.width
                        let visSlideH = isRot ? bestSize.width : bestSize.height
                        
                        let isPortraitWithLandscapeSlide = (visPageH > visPageW && visSlideW > visSlideH)
                        let isTinyEmbeddedSlide = (bestSize.width * bestSize.height) / (firstMediaBox.width * firstMediaBox.height) < 0.65
                        let isSubPageSlide = firstMediaBox.width > 0 && firstMediaBox.height > 0 &&
                            (isPortraitWithLandscapeSlide || (isTinyEmbeddedSlide && (visSlideW / visPageW <= 0.85 || visSlideH / visPageH <= 0.85)))
                        
                        if isSubPageSlide {
                            detectedCols = 1
                            detectedRows = 1
                            let cx = xCenters[0]
                            let cy = yCenters[0]
                            let cell = CGRect(
                                x: cx - bestSize.width / 2.0,
                                y: cy - bestSize.height / 2.0,
                                width: bestSize.width,
                                height: bestSize.height
                            )
                            candidateGridCells.append(cell.insetBy(dx: 1.0, dy: 1.0))
                        }
                    }
                }
            }
        }
        
        // Stage B: Ink-Band Projection Fallback for Borderless Handouts
        if candidateGridCells.isEmpty {
            if let inkGrid = Self.detectInkGrid(in: srcDoc, samplePages: samplePages) {
                candidateGridCells = inkGrid.cells
                detectedRows = inkGrid.rows
                detectedCols = inkGrid.cols
            }
        }
        
        let isMulti = !candidateGridCells.isEmpty
        
        // Stage C: Reading Order & Partial Last-Page Empty Slot Filtering
        var finalTiles: [SlideTile] = []
        var isRowMajor = true
        
        if isMulti {
            isRowMajor = Self.detectReadingOrder(in: srcDoc, pdfDoc: pdfDoc, samplePages: samplePages, cells: candidateGridCells, cols: detectedCols)
            
            // Ensure reading order
            let sortedCells: [CGRect]
            if isRowMajor {
                sortedCells = candidateGridCells
            } else {
                // Column-major: sort by X then Y
                var colMajor: [CGRect] = []
                for c in 0..<detectedCols {
                    for r in 0..<detectedRows {
                        let idx = r * detectedCols + c
                        if idx < candidateGridCells.count {
                            colMajor.append(candidateGridCells[idx])
                        }
                    }
                }
                sortedCells = colMajor
            }
            
            // Walk pages and drop empty slots (especially on the last page)
            let maxPagesToScan = min(totalPages, 30)
            for pageIndex in 1...maxPagesToScan {
                guard let page = srcDoc.page(at: pageIndex) else { continue }
                let pdfPage = pdfDoc?.page(at: pageIndex - 1)
                
                for cell in sortedCells {
                    if Self.isCellOccupied(cell: cell, srcPage: page, pdfPage: pdfPage) {
                        finalTiles.append(SlideTile(pageIndex: pageIndex, rectInPage: cell))
                    }
                }
            }
            if totalPages > maxPagesToScan {
                if totalPages > maxPagesToScan + 1 {
                    for pageIndex in (maxPagesToScan + 1)..<totalPages {
                        for cell in sortedCells {
                            finalTiles.append(SlideTile(pageIndex: pageIndex, rectInPage: cell))
                        }
                    }
                }
                if let lastPage = srcDoc.page(at: totalPages) {
                    let lastPDFPage = pdfDoc?.page(at: totalPages - 1)
                    for cell in sortedCells {
                        if Self.isCellOccupied(cell: cell, srcPage: lastPage, pdfPage: lastPDFPage) {
                            finalTiles.append(SlideTile(pageIndex: totalPages, rectInPage: cell))
                        }
                    }
                }
            }
        } else {
            // Standard 1-up slide deck
            for pageIndex in 1...totalPages {
                guard let page = srcDoc.page(at: pageIndex) else { continue }
                let rect = page.getBoxRect(.mediaBox)
                finalTiles.append(SlideTile(pageIndex: pageIndex, rectInPage: rect))
            }
        }
        
        let summary: String
        if isMulti {
            if detectedRows == 1 && detectedCols == 1 {
                summary = "Detected 1 slide per page handout (\(finalTiles.count) slides total, trimmed white borders)"
            } else {
                summary = "Detected \(detectedRows * detectedCols) slides per page (\(detectedRows)×\(detectedCols) handout, \(finalTiles.count) slides total)"
            }
        } else {
            summary = "Standard presentation deck (1 slide per page, \(totalPages) slides total)"
        }
        
        return HandoutDetectionResult(
            isMultiSlideHandout: isMulti,
            rows: isMulti ? detectedRows : 1,
            columns: isMulti ? detectedCols : 1,
            detectedGridPerPage: isMulti ? (detectedRows * detectedCols) : 1,
            totalDetectedSlides: finalTiles.count,
            slideTiles: finalTiles,
            isRowMajor: isRowMajor,
            summary: summary
        )
    }
    
    // MARK: - 2. Vector De-Gridding & Re-Layout
    
    /// Re-lays out slides into 1-up, 2-up (with optional Cornell notes), 2×2, or 3×2 without rasterization.
    @concurrent
    func createNUpSlides(
        sourceURL: URL,
        outputURL: URL,
        layout: NUpLayout,
        password: String? = nil
    ) async throws {
        try Task.checkCancellation()
        guard PDFFileIdentifier.isPDF(sourceURL) else {
            throw PDFEngineError.unsupportedFormat(sourceURL.pathExtension)
        }
        guard let srcDoc = CGPDFDocument(sourceURL as CFURL) else {
            throw PDFEngineError.unreadableDocument("Cannot open source PDF for N-Up processing.")
        }
        if srcDoc.isEncrypted && !srcDoc.isUnlocked {
            _ = srcDoc.unlockWithPassword(password ?? "")
            guard srcDoc.isUnlocked else {
                throw PDFEngineError.lockedDocument(sourceURL.lastPathComponent)
            }
        }

        let pdfDoc = PDFDocument(url: sourceURL)
        if let pdfDoc, pdfDoc.isLocked {
            _ = pdfDoc.unlock(withPassword: password ?? "")
        }
        let detection = detectHandoutGrid(in: srcDoc, pdfDoc: pdfDoc)
        let tiles = detection.slideTiles
        guard !tiles.isEmpty else { return }
        try Task.checkCancellation()

        // Write into a temporary item beside outputURL so cancellation or failure never truncates a pre-existing file.
        let fileManager = FileManager.default
        let scratchDir = (try? fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: outputURL,
            create: true
        )) ?? fileManager.temporaryDirectory.appendingPathComponent("ExtractInteractLayout-\(UUID().uuidString)", isDirectory: true)
        if !fileManager.fileExists(atPath: scratchDir.path) {
            try fileManager.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        }
        defer { try? fileManager.removeItem(at: scratchDir) }
        let stagingURL = scratchDir.appendingPathComponent(outputURL.lastPathComponent)

        if layout == .oneByOne {
            try await generateOneByOneDeck(srcDoc: srcDoc, tiles: tiles, outputURL: stagingURL)
        } else {
            try await generateMultiUpHandout(srcDoc: srcDoc, tiles: tiles, layout: layout, outputURL: stagingURL)
        }
        try Task.checkCancellation()

        // Preserve and remap outline TOC bookmarks
        if let pdfDoc,
           let outDoc = PDFDocument(url: stagingURL) {
            let srcItems = PDFOutlineEngine.shared.extractTOC(from: pdfDoc, title: sourceURL.lastPathComponent).items
            if !srcItems.isEmpty {
                let perPage = layout == .oneByOne ? 1 : layout.slidesPerPage
                var mappedItems: [PDFTOCItem] = []

                for item in srcItems {
                    // Find first tile index corresponding to or after source page
                    if let tileIdx = tiles.firstIndex(where: { $0.pageIndex >= item.pageNumber }) {
                        let destPage = (tileIdx / perPage) + 1
                        mappedItems.append(PDFTOCItem(title: item.title, pageNumber: destPage, level: item.level))
                    }
                }

                var deduped: [PDFTOCItem] = []
                for m in mappedItems {
                    if let last = deduped.last, last.title == m.title && last.pageNumber == m.pageNumber && last.level == m.level {
                        continue
                    }
                    deduped.append(m)
                }

                if !deduped.isEmpty {
                    _ = PDFOutlineEngine.shared.embedTOC(in: outDoc, items: deduped)
                    do {
                        try PDFDocumentSaver.write(outDoc, to: stagingURL)
                    } catch {
                        // The re-laid-out PDF is already staged; it only goes without its bookmarks.
                        log.error("Could not carry over bookmarks")
                    }
                }
            }
        }
        try Task.checkCancellation()

        if fileManager.fileExists(atPath: outputURL.path) {
            _ = try fileManager.replaceItemAt(outputURL, withItemAt: stagingURL)
        } else {
            try fileManager.moveItem(at: stagingURL, to: outputURL)
        }
    }
    
    // MARK: - 3. Output Generators
    
    /// Generates a clean, 1-slide-per-page vector presentation deck.
    private func generateOneByOneDeck(
        srcDoc: CGPDFDocument,
        tiles: [SlideTile],
        outputURL: URL
    ) async throws {
        // Calculate median width, height, and aspect ratio across tiles to lock standard presentation canvas
        let sampleTiles = Array(tiles.prefix(30))
        let visualSizes = sampleTiles.compactMap { tile -> CGSize? in
            guard let page = srcDoc.page(at: tile.pageIndex) else { return nil }
            let rot = Int(page.rotationAngle)
            let rad = -CGFloat(rot) * .pi / 180.0
            let t = CGAffineTransform(rotationAngle: rad)
            return tile.rectInPage.applying(t).standardized.size
        }
        let widths = (visualSizes.isEmpty ? sampleTiles.map { $0.rectInPage.width } : visualSizes.map { $0.width }).sorted()
        let heights = (visualSizes.isEmpty ? sampleTiles.map { $0.rectInPage.height } : visualSizes.map { $0.height }).sorted()
        let medianW = widths[widths.count / 2]
        let medianH = heights[heights.count / 2]
        let medianAspect = medianW / max(1.0, medianH)
        
        // Base standard presentation height at 540 pt, lock width to exact consensus aspect ratio
        let targetH: CGFloat = 540.0
        let targetW: CGFloat = (targetH * medianAspect).rounded()
        var pageBox = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        
        guard let consumer = CGDataConsumer(url: outputURL as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &pageBox, nil) else {
            throw PDFEngineError.outputCreationFailed("Unable to create target PDF context.")
        }
        
        for tile in tiles {
            try Task.checkCancellation()
            autoreleasepool {
                guard let page = srcDoc.page(at: tile.pageIndex) else { return }
                
                context.beginPDFPage(nil)
                context.saveGState()
                
                // Strictly clip to target page canvas
                context.clip(to: pageBox)
                
                let rot = Int(page.rotationAngle)
                let rad = -CGFloat(rot) * .pi / 180.0
                let rotTransform = CGAffineTransform(rotationAngle: rad)
                let visualBox = tile.rectInPage.applying(rotTransform).standardized
                
                // Uniform scaling strictly locking aspect ratio
                let scaleW = targetW / max(1.0, visualBox.width)
                let scaleH = targetH / max(1.0, visualBox.height)
                let scale = min(scaleW, scaleH)
                let drawW = (visualBox.width * scale).rounded()
                let drawH = (visualBox.height * scale).rounded()
                let drawX = (targetW - drawW) / 2.0
                let drawY = (targetH - drawH) / 2.0
                
                context.translateBy(x: drawX, y: drawY)
                context.scaleBy(x: scale, y: scale)
                
                var t = rotTransform
                let translatedBox = tile.rectInPage.applying(t)
                t = t.concatenating(CGAffineTransform(translationX: -translatedBox.minX, y: -translatedBox.minY))
                context.concatenate(t)
                
                context.drawPDFPage(page)
                context.restoreGState()
                context.endPDFPage()
            }
        }
        context.closePDF()
    }
    
    /// Generates multi-up handouts (2×1, 2×1+Notes, 2×2, 3×2) on standard A4 paper.
    private func generateMultiUpHandout(
        srcDoc: CGPDFDocument,
        tiles: [SlideTile],
        layout: NUpLayout,
        outputURL: URL
    ) async throws {
        // A4 Paper: Portrait (595.28 x 841.89) or Landscape (841.89 x 595.28)
        let isLandscape = (layout == .twoByTwo)
        let pageWidth: CGFloat = isLandscape ? 841.89 : 595.28
        let pageHeight: CGFloat = isLandscape ? 595.28 : 841.89
        var pageBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        
        guard let consumer = CGDataConsumer(url: outputURL as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &pageBox, nil) else {
            throw PDFEngineError.outputCreationFailed("Unable to create target PDF context.")
        }
        
        let margin: CGFloat = 26.0
        let colSpacing: CGFloat = 16.0
        let rowSpacing: CGFloat = 20.0
        let labelHeight: CGFloat = 13.0
        
        let rows = layout.rows
        let cols = layout.columns
        let hasNotes = layout.hasNoteLines
        
        var tileIndex = 0
        let totalTiles = tiles.count
        
        while tileIndex < totalTiles {
            try Task.checkCancellation()
            autoreleasepool {
                context.beginPDFPage(nil)
                
                if hasNotes {
                    // Cornell 2-up with Notes
                    // Left 58% for slides, Right 42% for ruled lines
                    let notesGap: CGFloat = 18.0
                    let slideColWidth = (pageBox.width - (2.0 * margin) - notesGap) * 0.58
                    let notesColWidth = (pageBox.width - (2.0 * margin) - notesGap) * 0.42
                    let notesX = margin + slideColWidth + notesGap
                    
                    let availHeight = pageBox.height - (2.0 * margin) - (CGFloat(rows - 1) * rowSpacing)
                    let cellHeight = availHeight / CGFloat(rows)
                    
                    for r in 0..<rows {
                        guard tileIndex < totalTiles else { break }
                        let tile = tiles[tileIndex]
                        guard let page = srcDoc.page(at: tile.pageIndex) else {
                            tileIndex += 1
                            continue
                        }
                        
                        let cellX = margin
                        let cellY = pageBox.height - margin - CGFloat(r + 1) * cellHeight - CGFloat(r) * rowSpacing
                        
                        let rot = Int(page.rotationAngle)
                        let rad = -CGFloat(rot) * .pi / 180.0
                        let rotTransform = CGAffineTransform(rotationAngle: rad)
                        let visualBox = tile.rectInPage.applying(rotTransform).standardized
                        
                        let scale = min(slideColWidth / max(visualBox.width, 1.0),
                                        (cellHeight - labelHeight) / max(visualBox.height, 1.0))
                        let drawW = visualBox.width * scale
                        let drawH = visualBox.height * scale
                        let drawX = cellX + (slideColWidth - drawW) / 2.0
                        let drawY = cellY + labelHeight + (cellHeight - labelHeight - drawH) / 2.0
                        
                        // Strict clipping to slide box prevents bleed from adjacent slides on the source page
                        context.saveGState()
                        context.clip(to: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
                        context.translateBy(x: drawX, y: drawY)
                        context.scaleBy(x: scale, y: scale)
                        
                        var t = rotTransform
                        let translatedBox = tile.rectInPage.applying(t)
                        t = t.concatenating(CGAffineTransform(translationX: -translatedBox.minX, y: -translatedBox.minY))
                        context.concatenate(t)
                        
                        context.drawPDFPage(page)
                        context.restoreGState()
                        
                        // Thin frame
                        context.setStrokeColor(CGColor(gray: 0.72, alpha: 0.85))
                        context.setLineWidth(0.65)
                        context.stroke(CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
                        
                        // Slide number
                        Self.drawSlideLabel(text: "Slide \(tileIndex + 1)", x: drawX + drawW / 2.0, y: drawY - 9.0, in: context)
                        
                        // Ruled Cornell note lines in the right column
                        Self.drawNoteLines(in: context, rect: CGRect(x: notesX, y: cellY + 4.0, width: notesColWidth, height: cellHeight - 6.0))
                        
                        tileIndex += 1
                    }
                } else {
                    // Standard multi-up grid
                    let availWidth = pageBox.width - (2.0 * margin) - (CGFloat(cols - 1) * colSpacing)
                    let cellWidth = availWidth / CGFloat(cols)
                    let availHeight = pageBox.height - (2.0 * margin) - (CGFloat(rows - 1) * rowSpacing)
                    let cellHeight = availHeight / CGFloat(rows)
                    
                    for r in 0..<rows {
                        for c in 0..<cols {
                            guard tileIndex < totalTiles else { break }
                            let tile = tiles[tileIndex]
                            guard let page = srcDoc.page(at: tile.pageIndex) else {
                                tileIndex += 1
                                continue
                            }
                            
                            let cellX = margin + CGFloat(c) * (cellWidth + colSpacing)
                            let cellY = pageBox.height - margin - CGFloat(r + 1) * cellHeight - CGFloat(r) * rowSpacing
                            
                            let rot = Int(page.rotationAngle)
                            let rad = -CGFloat(rot) * .pi / 180.0
                            let rotTransform = CGAffineTransform(rotationAngle: rad)
                            let visualBox = tile.rectInPage.applying(rotTransform).standardized
                            
                            let scale = min(cellWidth / max(visualBox.width, 1.0),
                                            (cellHeight - labelHeight) / max(visualBox.height, 1.0))
                            let drawW = visualBox.width * scale
                            let drawH = visualBox.height * scale
                            let drawX = cellX + (cellWidth - drawW) / 2.0
                            let drawY = cellY + labelHeight + (cellHeight - labelHeight - drawH) / 2.0
                            
                            // Strict clipping prevents neighboring slides from bleeding
                            context.saveGState()
                            context.clip(to: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
                            context.translateBy(x: drawX, y: drawY)
                            context.scaleBy(x: scale, y: scale)
                            
                            var t = rotTransform
                            let translatedBox = tile.rectInPage.applying(t)
                            t = t.concatenating(CGAffineTransform(translationX: -translatedBox.minX, y: -translatedBox.minY))
                            context.concatenate(t)
                            
                            context.drawPDFPage(page)
                            context.restoreGState()
                            
                            // Border frame
                            context.setStrokeColor(CGColor(gray: 0.72, alpha: 0.85))
                            context.setLineWidth(0.65)
                            context.stroke(CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
                            
                            // Slide label
                            Self.drawSlideLabel(text: "Slide \(tileIndex + 1)", x: drawX + drawW / 2.0, y: drawY - 9.0, in: context)
                            
                            tileIndex += 1
                        }
                    }
                }
                
                context.endPDFPage()
            }
        }
        context.closePDF()
    }
    
    // MARK: - 4. Drawing & Geometry Helpers
    
    private static func drawSlideLabel(text: String, x: CGFloat, y: CGFloat, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica" as CFString, 7.5, nil)
        let attrStr = NSAttributedString(string: text, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0.45, alpha: 0.9)
        ])
        let line = CTLineCreateWithAttributedString(attrStr)
        let labelW = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textPosition = CGPoint(x: x - labelW / 2.0, y: y)
        CTLineDraw(line, context)
    }
    
    private static func drawNoteLines(in context: CGContext, rect: CGRect) {
        let lineSpacing: CGFloat = 18.0
        context.saveGState()
        context.setStrokeColor(CGColor(gray: 0.82, alpha: 0.8))
        context.setLineWidth(0.5)
        
        var y = rect.maxY - 8.0
        while y >= rect.minY + 6.0 {
            context.move(to: CGPoint(x: rect.minX, y: y))
            context.addLine(to: CGPoint(x: rect.maxX, y: y))
            y -= lineSpacing
        }
        context.strokePath()
        context.restoreGState()
    }
    
    private static func spread(_ items: [Int], count: Int) -> [Int] {
        guard items.count > count, count > 1 else { return items }
        let step = Double(items.count - 1) / Double(count - 1)
        var result: [Int] = []
        for i in 0..<count {
            let idx = Int((Double(i) * step).rounded())
            result.append(items[min(idx, items.count - 1)])
        }
        return Array(Set(result)).sorted()
    }
    
    private static func findDominantBoxSize(in rects: [CGRect]) -> CGSize? {
        guard !rects.isEmpty else { return nil }
        var bins: [(size: CGSize, count: Int)] = []
        for r in rects {
            let s = CGSize(width: r.width.rounded(), height: r.height.rounded())
            if let idx = bins.firstIndex(where: { abs($0.size.width - s.width) <= 2.0 && abs($0.size.height - s.height) <= 2.0 }) {
                bins[idx].count += 1
            } else {
                bins.append((size: s, count: 1))
            }
        }
        bins.sort { $0.count > $1.count }
        return bins.first?.size
    }
    
    private static func clusterCoordinates(_ coords: [CGFloat], tolerance: CGFloat) -> [CGFloat] {
        var clusters: [(sum: CGFloat, count: Int)] = []
        for c in coords {
            if let idx = clusters.firstIndex(where: { abs(($0.sum / CGFloat($0.count)) - c) <= tolerance }) {
                clusters[idx].sum += c
                clusters[idx].count += 1
            } else {
                clusters.append((sum: c, count: 1))
            }
        }
        return clusters.map { $0.sum / CGFloat($0.count) }.sorted()
    }
    
    // MARK: - 5. Cell Occupancy & Ink Verification
    
    private static func isCellOccupied(cell: CGRect, srcPage: CGPDFPage, pdfPage: PDFPage?) -> Bool {
        // 1. Text Check: check if text characters exist inside cell
        if let page = pdfPage {
            if let sel = page.selection(for: cell.insetBy(dx: 6, dy: 6)) {
                let text = (sel.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let alpha = text.filter { $0.isLetter || $0.isNumber }
                if alpha.count >= 3 {
                    return true
                }
            }
        }
        
        // 2. Ink Density Check: sample light raster bitmap
        let scale: CGFloat = 0.5
        let w = max(2, Int(cell.width * scale))
        let h = max(2, Int(cell.height * scale))
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return true }
        
        ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -cell.minX, y: -cell.minY)
        ctx.drawPDFPage(srcPage)
        ctx.restoreGState()
        
        guard let data = ctx.data else { return true }
        let ptr = data.bindMemory(to: UInt8.self, capacity: w * h)
        
        var darkPixels = 0
        let total = w * h
        for i in 0..<total {
            if ptr[i] < 235 {
                darkPixels += 1
            }
        }
        let inkRatio = Double(darkPixels) / Double(total)
        return inkRatio >= 0.003
    }
    
    private static func detectReadingOrder(
        in srcDoc: CGPDFDocument,
        pdfDoc: PDFDocument?,
        samplePages: [Int],
        cells: [CGRect],
        cols: Int
    ) -> Bool {
        guard let pdf = pdfDoc, cols > 1 else { return true }
        for pNum in samplePages.prefix(3) {
            guard let page = pdf.page(at: pNum - 1) else { continue }
            // Check slide numbers in first 2 rows
            var rowValues: [Int] = []
            for (_, cell) in cells.prefix(cols * 2).enumerated() {
                let checkRect = CGRect(x: cell.minX, y: max(0, cell.minY - 18), width: cell.width, height: 16)
                if let sel = page.selection(for: checkRect), let s = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let val = Int(s) {
                    rowValues.append(val)
                }
            }
            if rowValues.count >= 3 {
                // If numbers increase along rows (e.g. 1, 2, 3...)
                let isRowSeq = zip(rowValues, rowValues.dropFirst()).allSatisfy { $0 < $1 }
                return isRowSeq
            }
        }
        return true
    }
    
    private static func detectInkGrid(in srcDoc: CGPDFDocument, samplePages: [Int]) -> (cells: [CGRect], rows: Int, cols: Int)? {
        guard let firstPage = srcDoc.page(at: samplePages[0]) else { return nil }
        let mediaBox = firstPage.getBoxRect(.mediaBox)
        let rot = ((Int(firstPage.rotationAngle) % 360) + 360) % 360
        let visW = (rot == 90 || rot == 270) ? mediaBox.height : mediaBox.width
        let visH = (rot == 90 || rot == 270) ? mediaBox.width : mediaBox.height

        let targetScale: CGFloat = 0.5
        let w = max(2, Int(visW * targetScale))
        let h = max(2, Int(visH * targetScale))
        let canvasRect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        let drawTransform = firstPage.getDrawingTransform(.mediaBox, rect: canvasRect, rotate: 0, preserveAspectRatio: false)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        
        // Sum ink across sampled pages
        var rowInk = [Int](repeating: 0, count: h)
        var colInk = [Int](repeating: 0, count: w)
        
        for pNum in samplePages.prefix(3) {
            guard let page = srcDoc.page(at: pNum) else { continue }
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            ctx.fill(canvasRect)
            
            let pTransform = page.getDrawingTransform(.mediaBox, rect: canvasRect, rotate: 0, preserveAspectRatio: false)
            ctx.saveGState()
            ctx.concatenate(pTransform)
            ctx.drawPDFPage(page)
            ctx.restoreGState()
            
            guard let data = ctx.data else { continue }
            let ptr = data.bindMemory(to: UInt8.self, capacity: w * h)
            
            for y in 0..<h {
                var sum = 0
                for x in 0..<w {
                    let val = ptr[y * w + x]
                    if val < 240 {
                        sum += 1
                        colInk[x] += 1
                    }
                }
                rowInk[y] += sum
            }
        }
        
        // Find row bands separated by clear gaps (row 0 in `ptr` is the visual TOP of the page)
        let rowThreshold = Int(Double(w) * 0.03)
        var inRowBand = false
        var rowBands: [(start: Int, end: Int)] = []
        var startY = 0
        
        for y in 0..<h {
            if rowInk[y] > rowThreshold {
                if !inRowBand {
                    inRowBand = true
                    startY = y
                }
            } else {
                if inRowBand {
                    inRowBand = false
                    if y - startY >= Int(Double(h) * 0.10) {
                        rowBands.append((startY, y))
                    }
                }
            }
        }
        if inRowBand && (h - startY) >= Int(Double(h) * 0.10) {
            rowBands.append((startY, h))
        }
        
        // Find column bands
        let colThreshold = Int(Double(h) * 0.03)
        var inColBand = false
        var colBands: [(start: Int, end: Int)] = []
        var startX = 0
        
        for x in 0..<w {
            if colInk[x] > colThreshold {
                if !inColBand {
                    inColBand = true
                    startX = x
                }
            } else {
                if inColBand {
                    inColBand = false
                    if x - startX >= Int(Double(w) * 0.15) {
                        colBands.append((startX, x))
                    }
                }
            }
        }
        if inColBand && (w - startX) >= Int(Double(w) * 0.15) {
            colBands.append((startX, w))
        }
        
        let singleBandHFrac = rowBands.count == 1 ? CGFloat(rowBands[0].end - rowBands[0].start) / CGFloat(h) : 1.0
        let singleBandWFrac = colBands.count == 1 ? CGFloat(colBands[0].end - colBands[0].start) / CGFloat(w) : 1.0
        let singleBandAreaFrac = singleBandHFrac * singleBandWFrac
        let isSingleSubPageBand = rowBands.count == 1 && colBands.count == 1
            && singleBandAreaFrac <= 0.50
            && (singleBandHFrac <= 0.55 || singleBandWFrac <= 0.55)
        
        guard (rowBands.count >= 2 || colBands.count >= 2 || isSingleSubPageBand),
              (rowBands.count * colBands.count >= 1),
              (rowBands.count * colBands.count <= 12) else {
            return nil
        }
        
        // Compute median canvas-space dimensions for uniform consensus across cells
        let canvasBandWidths = colBands.map { CGFloat($0.end - $0.start) }
        let canvasBandHeights = rowBands.map { CGFloat($0.end - $0.start) }
        let medianCanvasW = canvasBandWidths.sorted()[canvasBandWidths.count / 2]
        let medianCanvasH = canvasBandHeights.sorted()[canvasBandHeights.count / 2]
        
        // Slide handout cells are presentation slides: width MUST exceed height (aspect ratio ~ 4:3 or 16:9),
        // and multi-row / multi-column bands must have uniform slide dimensions (a title banner + taller body + footer is a 1-up slide).
        if (rowBands.count >= 2 || colBands.count >= 2) && medianCanvasH > medianCanvasW * 1.05 {
            return nil
        }
        let nonUniformRows = canvasBandHeights.contains { abs($0 - medianCanvasH) > max(6.0, medianCanvasH * 0.35) }
        let nonUniformCols = canvasBandWidths.contains { abs($0 - medianCanvasW) > max(6.0, medianCanvasW * 0.35) }
        if (rowBands.count >= 2 && nonUniformRows) || (colBands.count >= 2 && nonUniformCols) {
            return nil
        }
        
        let invTransform = drawTransform.inverted()
        var cells: [CGRect] = []
        let sortedRows = rowBands.sorted { $0.start < $1.start } // Visual top (row 0) to bottom (row h)
        let sortedCols = colBands.sorted { $0.start < $1.start } // Visual left to right
        
        for r in sortedRows {
            for c in sortedCols {
                let midCanvasX = CGFloat(c.start + c.end) / 2.0
                // Bitmap memory row `0` corresponds to `ctx` top (`y = h`).
                let midCanvasY = CGFloat(h) - (CGFloat(r.start + r.end) / 2.0)
                let canvasCell = CGRect(
                    x: midCanvasX - medianCanvasW / 2.0,
                    y: midCanvasY - medianCanvasH / 2.0,
                    width: medianCanvasW,
                    height: medianCanvasH
                )
                let pdfCell = canvasCell.applying(invTransform).standardized
                cells.append(pdfCell)
            }
        }
        
        return (cells, sortedRows.count, sortedCols.count)
    }
}
