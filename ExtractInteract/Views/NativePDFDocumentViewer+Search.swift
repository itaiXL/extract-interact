//
//  NativePDFDocumentViewer+Search.swift
//  ExtractInteract
//
//  The viewer's search bar and search, hotspot scanning, OCR and export operations.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

extension NativePDFDocumentViewer {
    // MARK: - Docked Search Bar (⌘F with Exact & Intelligent Fuzzy)
    var searchBarView: some View {
        HStack(spacing: 8) {
            // Search Icon with subtle indicator
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(search.isSearching ? Color.accentColor : Color.secondary)
            
            // Search Input Field
            TextField("Find in text & figures (⌘F)...", text: Bindable(search).searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isSearchFieldFocused)
                .onSubmit {
                    if NSEvent.modifierFlags.contains(.shift) {
                        navigateSearch(forward: false)
                    } else {
                        navigateSearch(forward: true)
                    }
                }
                .onExitCommand {
                    closeSearch()
                }
                .onChange(of: search.searchQuery) { _, newQuery in
                    debounceAndPerformSearch(query: newQuery)
                }
                .frame(minWidth: 100, idealWidth: 260)
            
            // Clear query button
            if !search.searchQuery.isEmpty {
                Button {
                    search.searchQuery = ""
                    clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search query")
            }
            
            Divider().frame(height: 16)
            
            // Search Progress & Match Counter
            if search.isSearching || search.prewarmPercent != nil {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.small)
                    Text(search.searchStatus).monospacedDigit()
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } else if !search.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if search.searchResults.isEmpty {
                    Text("No matches")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 4) {
                        Text("\(search.currentSearchIndex + 1) of \(search.searchResults.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                        
                        // Active match layer badge
                        if search.currentSearchIndex >= 0 && search.currentSearchIndex < search.searchResults.count {
                            let match = search.searchResults[search.currentSearchIndex]
                            Text(match.layer == .digitalText ? "Digital" : "Figure OCR")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(match.layer == .digitalText ? Color.blue.opacity(0.15) : Color.orange.opacity(0.2))
                                .foregroundStyle(match.layer == .digitalText ? Color.blue : Color.orange)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                }
            }
            
            // Stepper Arrows (Prev / Next)
            HStack(spacing: 2) {
                Button {
                    navigateSearch(forward: false)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(search.searchResults.isEmpty)
                .help("Previous Match [⇧⌘G or Shift+Enter]")
                
                Button {
                    navigateSearch(forward: true)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(search.searchResults.isEmpty)
                .help("Next Match [⌘G or Enter]")
            }
            
            Divider().frame(height: 16)
            
            // Fuzzy Search Toggle Pill
            Button {
                search.isFuzzySearch.toggle()
                performSearch(query: search.searchQuery, isFuzzy: search.isFuzzySearch)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Fuzzy")
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(search.isFuzzySearch ? Color.purple.opacity(0.2) : Color.primary.opacity(0.05))
                .foregroundStyle(search.isFuzzySearch ? Color.purple : Color.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(search.isFuzzySearch ? Color.purple.opacity(0.5) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Intelligent Fuzzy Search (Typo & diacritic tolerant)\nMatches scientific terms, misspellings, and OCR variance.")
            
            Spacer()
            
            // Close Search Button (Esc)
            Button {
                closeSearch()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(5)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Close Search [Esc]")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(NativeVisualEffectView(material: .headerView, blendingMode: .withinWindow))
        .overlay(Divider(), alignment: .bottom)
    }
    
    // MARK: - Search Operations
    func toggleSearch() {
        if search.isSearchVisible {
            if isSearchFieldFocused {
                closeSearch()
            } else {
                isSearchFieldFocused = true
            }
        } else {
            search.isSearchVisible = true
            if let document = docState.pdfDocument,
               PDFBackgroundDocument.deferSearchUntilFind(pageCount: document.pageCount),
               let background = docState.backgroundDocument {
                startSearchPrewarm(background, delayed: false)
            }
            isSearchFieldFocused = true
            if !search.searchResults.isEmpty {
                sidebar.sidebarMode = .results
            } else if !search.searchQuery.isEmpty {
                performSearch(query: search.searchQuery, isFuzzy: search.isFuzzySearch)
            }
        }
    }
    
    /// The query can still be waiting for the annotation scan when the
    /// shared index is already partway through the document.
    func startSearchPrewarm(_ background: PDFBackgroundDocument, delayed: Bool) {
        docState.searchPrewarmTask?.cancel()
        search.prewarmPercent = nil
        docState.searchPrewarmTask = Task(priority: delayed ? .utility : .userInitiated) { [weak search] in
            if delayed { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await background.prewarmSearchIndex { [weak search] percent in
                guard !Task.isCancelled, search?.isSearchVisible == true else { return }
                search?.prewarmPercent = percent
            }
            if !Task.isCancelled { search?.prewarmPercent = nil }
        }
    }

    func closeSearch() {
        search.isSearchVisible = false
        isSearchFieldFocused = false
        clearSearch()
    }
    
    func clearSearch() {
        // Keep prewarming through the first keystroke of a longer query.
        if !search.isSearchVisible || search.searchQuery.isEmpty {
            docState.searchPrewarmTask?.cancel()
            docState.searchPrewarmTask = nil
            search.prewarmPercent = nil
        }
        search.searchTask?.cancel()
        search.indexingPercent = nil
        search.searchTask = nil
        search.isSearching = false
        search.searchResults.removeAll()
        search.matchesPerPage.removeAll()
        search.searchGeneration &+= 1
        search.searchSelections.removeAll()
        search.searchMatchedHotspotIds.removeAll()
        search.activeSearchSelection = nil
        search.activeSearchHotspotId = nil
        search.currentSearchIndex = 0
        if sidebar.sidebarMode == .results {
            sidebar.sidebarMode = sidebar.previousSidebarMode
        }
        sidebar.isThumbnailFilterActive = false
        sidebar.isTOCFilterActive = false
    }
    
    func debounceAndPerformSearch(query: String) {
        search.searchTask?.cancel()
        search.indexingPercent = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            clearSearch()
            return
        }
        
        search.isSearching = true
        search.searchTask = Task {
            try? await Task.sleep(nanoseconds: 140_000_000) // 140ms debounce
            if Task.isCancelled { return }
            await performSearchAsync(query: trimmed, isFuzzy: search.isFuzzySearch)
        }
    }
    
    func performSearch(query: String, isFuzzy: Bool) {
        search.searchTask?.cancel()
        search.indexingPercent = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            clearSearch()
            return
        }
        
        search.isSearching = true
        search.searchTask = Task {
            await performSearchAsync(query: trimmed, isFuzzy: isFuzzy)
        }
    }
    
    @MainActor
    func performSearchAsync(query: String, isFuzzy: Bool) async {
        if let initialScan = docState.initialAnnotationScanTask {
            await initialScan.value
        }
        guard !Task.isCancelled else { return }
        guard let doc = docState.pdfDocument else {
            search.isSearching = false
            return
        }
        
        let candidatePages = Set(sidebar.notesByPage.keys)
            .union(sidebar.pagesWithTextBoxes)
            .union(docState.dirtyAnnotationPages)
        let rewritten = PDFSearchEngine.rewrittenLines(in: doc, candidateAnnotationPages: candidatePages)

        // The search runs on the background copy; matches come back as character ranges and are turned
        // into selections on the document that is on screen.
        let matches: [PDFSearchMatch]
        if let background = docState.backgroundDocument, await background.pageCount > 0 {
            let found = await background.search(
                query: query, pageHotspots: tools.pageHotspots, isFuzzy: isFuzzy, rewritten: rewritten
            ) { [weak search] percent in
                guard !Task.isCancelled else { return }
                search?.indexingPercent = percent
            }
            if Task.isCancelled { return }
            search.indexingPercent = nil
            matches = PDFSearchEngine.attachingSelections(found, in: doc)
        } else {
            // The file can no longer be opened a second time (moved or deleted): search the open copy here.
            matches = PDFSearchEngine.shared.searchNow(
                query: query, document: doc, pageHotspots: tools.pageHotspots, isFuzzy: isFuzzy, rewritten: rewritten
            )
        }
        
        guard !Task.isCancelled else { return }

        var counts: [Int: Int] = [:]
        for m in matches {
            counts[m.pageIndex, default: 0] += 1
        }
        self.search.searchResults = matches
        self.search.matchesPerPage = counts
        self.search.searchGeneration &+= 1
        self.search.isSearching = false
        self.search.currentSearchIndex = 0
        
        // Extract selections for PDFKit
        self.search.searchSelections = matches.compactMap { $0.selection }
        
        // Extract hotspot IDs for OCR overlays
        self.search.searchMatchedHotspotIds = Set(matches.compactMap { $0.hotspotId })
        
        if !matches.isEmpty {
            if sidebar.sidebarMode != .results {
                sidebar.previousSidebarMode = sidebar.sidebarMode
                sidebar.sidebarMode = .results
            }
            focusMatch(at: 0)
        } else {
            self.search.activeSearchSelection = nil
            self.search.activeSearchHotspotId = nil
        }
    }
    
    func navigateSearch(forward: Bool) {
        guard !search.searchResults.isEmpty else { return }
        if forward {
            search.currentSearchIndex = (search.currentSearchIndex + 1) % search.searchResults.count
        } else {
            search.currentSearchIndex = (search.currentSearchIndex - 1 + search.searchResults.count) % search.searchResults.count
        }
        focusMatch(at: search.currentSearchIndex)
    }
    
    func focusMatch(at index: Int) {
        guard index >= 0 && index < search.searchResults.count else { return }
        let match = search.searchResults[index]
        
        // Jump to page if different
        if match.pageIndex != docState.currentPageIndex {
            goToPage(match.pageIndex)
        }
        
        if let sel = match.selection {
            self.search.activeSearchSelection = sel
            self.search.activeSearchHotspotId = nil
            // Center match smoothly without flickering selection animation
            docState.primaryPDFView?.go(to: sel)
        } else if let spotId = match.hotspotId {
            self.search.activeSearchHotspotId = spotId
            self.search.activeSearchSelection = nil
            self.tools.isTextHotspotsVisible = true
            if let rect = match.normalizedRect, let doc = docState.pdfDocument, let page = doc.page(at: match.pageIndex) {
                let pageBounds = page.bounds(for: docState.primaryPDFView?.displayBox ?? .mediaBox)
                let tempSpot = Hotspot(
                    pageIndex: match.pageIndex,
                    x: rect.origin.x,
                    y: rect.origin.y,
                    width: rect.width,
                    height: rect.height
                )
                let pdfBox = tempSpot.pdfRect(in: pageBounds, rotation: page.rotation)
                let destination = PDFDestination(page: page, at: CGPoint(x: pdfBox.midX, y: pdfBox.midY))
                docState.primaryPDFView?.go(to: destination)
            }
        } else if let rect = match.matchRect, let doc = docState.pdfDocument, let page = doc.page(at: match.pageIndex) {
            self.search.activeSearchSelection = nil
            self.search.activeSearchHotspotId = nil
            let destination = PDFDestination(page: page, at: CGPoint(x: rect.minX, y: rect.maxY))
            docState.primaryPDFView?.go(to: destination)
        } else if let normRect = match.normalizedRect, let doc = docState.pdfDocument, let page = doc.page(at: match.pageIndex) {
            self.search.activeSearchSelection = nil
            self.search.activeSearchHotspotId = nil
            let pageBounds = page.bounds(for: docState.primaryPDFView?.displayBox ?? .mediaBox)
            let tempSpot = Hotspot(
                pageIndex: match.pageIndex,
                x: normRect.origin.x,
                y: normRect.origin.y,
                width: normRect.width,
                height: normRect.height
            )
            let pdfBox = tempSpot.pdfRect(in: pageBounds, rotation: page.rotation)
            let destination = PDFDestination(page: page, at: CGPoint(x: pdfBox.minX, y: pdfBox.maxY))
            docState.primaryPDFView?.go(to: destination)
        }
    }
    
    func commitPageInput() {
        let cleaned = docState.pageInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pageNumber = Int(cleaned) {
            let clamped = max(1, min(docState.totalPages, pageNumber))
            goToPage(clamped - 1)
            docState.pageInputText = "\(clamped)"
        } else {
            docState.pageInputText = "\(docState.currentPageIndex + 1)"
        }
        isPageInputFocused = false
    }
    
    /// How many pages on each side of the current one are scanned ahead of time.
    static let hotspotScanRadius = 3
    
    /// Detects figures (and text blocks, while they are shown) on the current page and its neighbours.
    ///
    /// Only pages near the reader are scanned, nearest first, and each page once. The work runs on the
    /// background copy of the document, never on the one being drawn, and a scan still in progress is
    /// cancelled as soon as the page changes. Pass `debounceMilliseconds > 0` during active scrolling so
    /// intermediate scrolled-past pages do not contend with PDFKit tile rendering.
    func loadHotspotsForCurrentPage(debounceMilliseconds: Int = 0) {
        guard let background = docState.backgroundDocument, docState.totalPages > 0 else { return }
        tools.imagePreScanTask?.cancel()
        if debounceMilliseconds > 0 {
            tools.figureImagePrewarmTask?.cancel()
        }

        let center = docState.currentPageIndex
        let wantsText = tools.isTextHotspotsVisible
        let ledger = tools.scanLedger
        
        var order = [center]
        for distance in 1...Self.hotspotScanRadius {
            order.append(center + distance)
            order.append(center - distance)
        }
        let pages = order.filter { $0 >= 0 && $0 < docState.totalPages }
        let needsWork = pages.contains { !ledger.imagePages.contains($0) || (wantsText && !ledger.textPages.contains($0)) }
        guard needsWork else { return }
        
        tools.imagePreScanTask = Task { @MainActor in
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                if Task.isCancelled { return }
                while !Task.isCancelled,
                      let pdfView = self.docState.primaryPDFView as? CustomPDFView,
                      pdfView.isActivelyScrolling {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                if Task.isCancelled { return }
            }
            guard self.tools.scanLedger === ledger,
                  self.docState.backgroundDocument === background else { return }

            var pending: [Int: [Hotspot]] = [:]
            
            // Publishes finished pages in one assignment, and only if something actually changed.
            @MainActor func publish() {
                guard self.tools.scanLedger === ledger else { return } // a different document was loaded meanwhile
                var all = self.tools.pageHotspots
                var changed = false
                for (pageIdx, spots) in pending where all[pageIdx] != spots {
                    all[pageIdx] = spots
                    changed = true
                }
                pending.removeAll()
                if changed {
                    self.tools.pageHotspots = all
                    if self.tools.isImageEditModeActive {
                        if debounceMilliseconds > 0 {
                            (self.docState.primaryPDFView as? CustomPDFView)?.schedulePrewarmEditModeVisiblePages(delay: 0.04)
                        } else {
                            (self.docState.primaryPDFView as? CustomPDFView)?.prewarmEditModeVisiblePages()
                        }
                    }
                }
            }
            
            for (position, pageIdx) in pages.enumerated() {
                if Task.isCancelled { break }
                
                if !ledger.imagePages.contains(pageIdx),
                   let found = await background.imageHotspots(pageIndex: pageIdx) {
                    ledger.imagePages.insert(pageIdx)
                    var spots = pending[pageIdx] ?? self.tools.pageHotspots[pageIdx] ?? []
                    spots.removeAll { $0.kind == .image }
                    spots.append(contentsOf: found)
                    pending[pageIdx] = spots
                }
                
                if wantsText, !ledger.textPages.contains(pageIdx),
                   let found = await background.textBlocks(pageIndex: pageIdx) {
                    ledger.textPages.insert(pageIdx)
                    var spots = pending[pageIdx] ?? self.tools.pageHotspots[pageIdx] ?? []
                    // Text already there (for example from Vision OCR) is kept as is.
                    if !spots.contains(where: { $0.kind == .text }) {
                        spots.append(contentsOf: found)
                    }
                    pending[pageIdx] = spots
                }
                
                // Show the page being read straight away; its neighbours follow together.
                if position == 0 { publish() }
            }
            publish()
        }
    }
    
    /// Called when text blocks are switched on: marks the page on screen immediately, then scans nearby pages.
    func ensureTextHotspotsLoaded() {
        guard let doc = docState.pdfDocument else { return }
        let customView = docState.primaryPDFView as? CustomPDFView

        // Every page on screen, not just the one the page field names. Continuous scroll shows
        // two or three at once, and loading only the nominal page left the boxes missing from
        // whichever page the reader was actually looking at.
        var pageIndices: [Int] = [docState.currentPageIndex]
        if let visible = customView?.visiblePages {
            pageIndices.append(contentsOf: visible.map { doc.index(for: $0) })
        }
        let targets = Set(pageIndices).filter { $0 != NSNotFound && $0 >= 0 && $0 < doc.pageCount }

        // Each page is read from the on-screen document on the main thread, which is safe and takes
        // a few milliseconds, so the boxes appear without waiting for the background scan.
        for idx in targets.sorted() {
            guard !tools.scanLedger.textPages.contains(idx), let page = doc.page(at: idx) else { continue }
            var existing = tools.pageHotspots[idx] ?? []
            if !existing.contains(where: { $0.kind == .text }) {
                existing.append(contentsOf: NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: idx))
                tools.pageHotspots[idx] = existing
                customView?.hotspotsByPage[idx] = existing
            }
            tools.scanLedger.textPages.insert(idx)
        }
        (docState.primaryPDFView as? CustomPDFView)?.isTextHotspotsVisible = tools.isTextHotspotsVisible
        (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
        
        loadHotspotsForCurrentPage()
    }
    
    func copyCurrentSlideHD() {
        guard let doc = docState.pdfDocument, let page = doc.page(at: docState.currentPageIndex) else { return }
        let retinaImage = NativePDFExtractor.shared.renderRetinaPage(page: page, scale: 3.0)
        let slideName = "\(docState.activeDocumentURL.deletingPathExtension().lastPathComponent)_p\(docState.currentPageIndex + 1)_HD"
        NativePDFExtractor.shared.writeImageToPasteboard(retinaImage, name: slideName)
        showToast("✓ Slide \(docState.currentPageIndex + 1) copied (3× Retina)!")
    }
    
    func copyCurrentSlideText() {
        guard let doc = docState.pdfDocument, let page = doc.page(at: docState.currentPageIndex) else { return }
        let text = NativePDFExtractor.shared.extractText(from: page)
        if text.isEmpty {
            showToast("No selectable text on slide. Use Vision OCR.")
        } else {
            let pb = NativePDFExtractor.activePasteboard
            pb.clearContents()
            pb.setString(text, forType: .string)
            showToast("✓ Copied slide text to clipboard!")
        }
    }
    
    func runVisionOCR(enhanced: Bool = false) {
        guard let doc = docState.pdfDocument, let page = doc.page(at: docState.currentPageIndex) else { return }
        let pageIdx = docState.currentPageIndex
        let effectiveEnhanced = enhanced
        let background = docState.backgroundDocument
        
        if effectiveEnhanced {
            showToast("🔍 Running Enhanced Deep OCR on slide...")
        } else {
            showToast("🔍 Running Vision Neural Engine OCR on slide...")
        }
        
        Task {
            let scale: CGFloat = effectiveEnhanced ? 2.0 : 1.5
            let offscreen = await background?.renderForVisionOCR(pageIndex: pageIdx, scale: scale)
            let cgImage: CGImage?
            let nativeTextSpots: [Hotspot]
            if let offscreen {
                cgImage = offscreen.cgImage
                nativeTextSpots = offscreen.nativeBlocks
            } else {
                cgImage = await MainActor.run { NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: scale) }
                nativeTextSpots = await MainActor.run { NativePDFExtractor.shared.extractTextBlocks(for: page, pageIndex: pageIdx) }
            }
            guard let cgImage else { return }
            let elements = await VisionOCRManager.shared.recognizeTextElements(in: cgImage, enhanced: effectiveEnhanced)
            
            guard !elements.isEmpty || !nativeTextSpots.isEmpty else {
                await MainActor.run {
                    self.showToast("Vision OCR found no text on this slide.")
                }
                return
            }
            
            // 2. Convert Vision OCR elements from rotated display coordinates back into canonical mediaBox normalized space
            let (mediaBox, toDisplay) = await MainActor.run {
                (page.bounds(for: .mediaBox), page.transform(for: .mediaBox))
            }
            let liveTextSpots: [Hotspot] = elements.map { elem in
                let mapped = Hotspot.normalizedMediaBoxRect(
                    fromDisplayNormalizedRect: elem.normalizedRect,
                    mediaBox: mediaBox,
                    transformToDisplay: toDisplay
                )
                return Hotspot(
                    pageIndex: pageIdx,
                    x: mapped.origin.x,
                    y: mapped.origin.y,
                    width: mapped.size.width,
                    height: mapped.size.height,
                    kind: .text,
                    text: elem.text
                )
            }
            
            // 3. Merge: Always preserve 100% of native digital text blocks.
            // Only add Vision OCR spots for text that isn't already covered by native text blocks (e.g. text inside images/tables).
            var mergedTextSpots: [Hotspot] = nativeTextSpots
            var addedFromOCR = 0
            for ocrSpot in liveTextSpots {
                let ocrRect = CGRect(x: ocrSpot.x, y: ocrSpot.y, width: ocrSpot.width, height: ocrSpot.height)
                let overlapsNative = nativeTextSpots.contains { nativeSpot in
                    let nativeRect = CGRect(x: nativeSpot.x, y: nativeSpot.y, width: nativeSpot.width, height: nativeSpot.height)
                    let inter = ocrRect.intersection(nativeRect)
                    if inter.isNull || inter.isEmpty { return false }
                    let interArea = inter.width * inter.height
                    let smallerArea = min(ocrRect.width * ocrRect.height, nativeRect.width * nativeRect.height)
                    return smallerArea > 0 && (interArea / smallerArea) > 0.35
                }
                if !overlapsNative {
                    mergedTextSpots.append(ocrSpot)
                    addedFromOCR += 1
                }
            }
            
            // 4. Sort all text hotspots in natural reading order (top-to-bottom, left-to-right)
            mergedTextSpots.sort { a, b in
                let midYA = a.y + a.height / 2.0
                let midYB = b.y + b.height / 2.0
                if abs(midYA - midYB) > 0.015 {
                    return midYA < midYB
                }
                return a.x < b.x
            }
            
            let fullText = mergedTextSpots.compactMap(\.text).joined(separator: "\n")
            await MainActor.run {
                // Copy full merged text to universal clipboard
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(fullText, forType: .string)
                
                // Cleanly replace any existing text hotspots on this slide with the merged text blocks
                // This preserves all .image (figure) hotspots while retaining all native text and adding image OCR text.
                var currentSpots = self.tools.pageHotspots[pageIdx] ?? []
                currentSpots.removeAll(where: { $0.kind == .text })
                currentSpots.append(contentsOf: mergedTextSpots)
                self.tools.pageHotspots[pageIdx] = currentSpots
                self.tools.isTextHotspotsVisible = true
                self.tools.ocredPages.insert(pageIdx)
                self.tools.scanLedger.textPages.insert(pageIdx)
                
                let modeNotice = effectiveEnhanced ? "Enhanced Deep OCR" : "Live Text"
                let totalCount = mergedTextSpots.count
                let totalPlural = totalCount == 1 ? "line" : "lines"
                if addedFromOCR > 0 && !nativeTextSpots.isEmpty {
                    let addedPlural = addedFromOCR == 1 ? "line" : "lines"
                    self.showToast("✓ \(modeNotice): \(totalCount) \(totalPlural) ready (+\(addedFromOCR) text \(addedPlural) found in figures)!")
                } else {
                    self.showToast("✓ \(modeNotice): \(totalCount) text \(totalPlural) ready to select (full text copied)!")
                }
            }
        }
    }
    
    func exportSearchablePDF() {
        guard !feedback.isExporting, prepareToLeaveDocument() else { return }
        let parentDir = docState.activeDocumentURL.deletingLastPathComponent()
        let base = docState.activeDocumentURL.deletingPathExtension().lastPathComponent

        let savePanel = NSSavePanel()
        savePanel.title = "Export Searchable PDF"
        savePanel.prompt = "Export"
        savePanel.nameFieldStringValue = "\(base) (Searchable).pdf"
        savePanel.directoryURL = parentDir
        savePanel.allowedContentTypes = [.pdf]
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false

        let startExport: (URL) -> Void = { outURL in
            guard canExportCopy(to: outURL) else { return }
            feedback.isExporting = true
            feedback.exportProgress = 0.0
            feedback.exportStatus = "Initializing Searchable PDF export..."
            showToast("🔍 Generating Searchable PDF with Neural Engine OCR...")
            let sourceURL = docState.activeDocumentURL
            let password = docState.backgroundDocument?.password
            let flatItems = flattenOutlineNodes(sidebar.outlineNodes)

            let fileManager = FileManager.default
            let stagingDir = (try? fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: outURL,
                create: true
            )) ?? fileManager.temporaryDirectory.appendingPathComponent("ExtractInteractOCR-\(UUID().uuidString)", isDirectory: true)
            try? fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let stagingURL = stagingDir.appendingPathComponent(outURL.lastPathComponent)

            feedback.currentExportTask = Task {
                defer { try? FileManager.default.removeItem(at: stagingDir) }
                do {
                    _ = try await PDFOCROrchestrator.shared.runChunkedOCR(
                        sourceURL: sourceURL,
                        outputURL: stagingURL,
                        password: password,
                        language: "eng",
                        preferredEngine: .visionEnhanced
                    ) { progress in
                        Task { @MainActor in
                            self.feedback.exportProgress = progress.fraction
                            self.feedback.exportStatus = progress.statusMessage
                            withAnimation(.easeInOut(duration: 0.15)) {
                                self.feedback.toastMessage = progress.statusMessage
                            }
                        }
                    }
                    try Task.checkCancellation()

                    if !flatItems.isEmpty {
                        _ = try await PDFOutlineEngine.shared.embedTOC(sourceURL: stagingURL, outputURL: stagingURL, items: flatItems)
                    }
                    try Task.checkCancellation()

                    if fileManager.fileExists(atPath: outURL.path) {
                        _ = try fileManager.replaceItemAt(outURL, withItemAt: stagingURL)
                    } else {
                        try fileManager.moveItem(at: stagingURL, to: outURL)
                    }

                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("✓ Searchable PDF exported successfully with bookmarks!")
                        NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("Export cancelled (existing file preserved)")
                    }
                } catch {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("OCR Export failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        if let window = docState.primaryPDFView?.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            savePanel.beginSheetModal(for: window) { response in
                if response == .OK, let outURL = savePanel.url { startExport(outURL) }
            }
        } else if savePanel.runModal() == .OK, let outURL = savePanel.url {
            startExport(outURL)
        }
    }

    func exportAllNativeImages() {
        guard !feedback.isExporting, prepareToLeaveDocument() else { return }
        let base = docState.activeDocumentURL.deletingPathExtension().lastPathComponent

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose a folder to create “\(base)_extracted_images”"
        panel.directoryURL = docState.activeDocumentURL.deletingLastPathComponent()

        let startExport: (URL) -> Void = { destinationDir in
            feedback.isExporting = true
            feedback.exportProgress = 0.0
            feedback.exportStatus = "Extracting all figures and images..."
            showToast("Starting export of all images...")
            let sourceURL = docState.activeDocumentURL
            let password = docState.backgroundDocument?.password

            feedback.currentExportTask = Task {
                do {
                    let res = try await NativePDFExtractor.shared.exportAllNativeImages(
                        from: sourceURL,
                        destinationDir: destinationDir,
                        password: password
                    ) { progress, status in
                        Task { @MainActor in
                            self.feedback.exportProgress = progress
                            self.feedback.exportStatus = status
                        }
                    }
                    // Publication is complete. A late cancellation cannot undo it.
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("✓ Successfully extracted \(res.imageURLs.count) images!")
                        NSWorkspace.shared.activateFileViewerSelecting([res.outputDirectory])
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("Export cancelled (no partial files retained)")
                    }
                } catch {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("Export failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        if let window = docState.primaryPDFView?.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, let dir = panel.url { startExport(dir) }
            }
        } else if panel.runModal() == .OK, let dir = panel.url {
            startExport(dir)
        }
    }

    func degridHandoutTo1Up() {
        guard !feedback.isExporting, prepareToLeaveDocument() else { return }
        guard let handout = docState.detectedHandout, handout.isMultiSlideHandout else { return }

        let parentDir = docState.activeDocumentURL.deletingLastPathComponent()
        let base = docState.activeDocumentURL.deletingPathExtension().lastPathComponent

        let savePanel = NSSavePanel()
        savePanel.title = "De-Grid Handout to 1-Up PDF"
        savePanel.prompt = "Save"
        savePanel.nameFieldStringValue = "\(base) [1 per page].pdf"
        savePanel.directoryURL = parentDir
        savePanel.allowedContentTypes = [.pdf]
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false

        let startDegrid: (URL) -> Void = { outURL in
            guard canExportCopy(to: outURL) else { return }
            feedback.isExporting = true
            feedback.exportProgress = 0.0
            feedback.exportStatus = "De-gridding handout into full-size slides..."
            showToast("✂️ De-gridding handout (\(handout.totalDetectedSlides) slides)...")
            let sourceURL = docState.activeDocumentURL
            let password = docState.backgroundDocument?.password

            feedback.currentExportTask = Task {
                do {
                    try await PDFSlideLayoutEngine.shared.createNUpSlides(
                        sourceURL: sourceURL,
                        outputURL: outURL,
                        layout: .oneByOne,
                        password: password
                    )
                    try Task.checkCancellation()
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("✓ De-gridded handout into \(handout.totalDetectedSlides) full-size slides!")
                        SecurityScopedBookmarkStore.shared.saveBookmark(for: outURL)
                        if self.isEmbedded {
                            self.loadDocument(for: outURL)
                        } else {
                            PDFDocumentWindowManager.shared.openViewer(for: outURL)
                        }
                        NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("De-grid cancelled (existing file preserved)")
                    }
                } catch {
                    await MainActor.run {
                        self.feedback.isExporting = false
                        self.feedback.currentExportTask = nil
                        self.showToast("De-grid failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        if let window = docState.primaryPDFView?.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            savePanel.beginSheetModal(for: window) { response in
                if response == .OK, let outURL = savePanel.url { startDegrid(outURL) }
            }
        } else if savePanel.runModal() == .OK, let outURL = savePanel.url {
            startDegrid(outURL)
        }
    }

    func cancelExport() {
        guard feedback.isExporting else { return }
        feedback.currentExportTask?.cancel()
        feedback.currentExportTask = nil
        feedback.isExporting = false
        feedback.exportProgress = 0.0
        feedback.exportStatus = ""
        showToast("Export cancelled (all partial files cleaned)")
    }
}
