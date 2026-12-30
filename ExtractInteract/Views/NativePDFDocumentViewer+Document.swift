//
//  NativePDFDocumentViewer+Document.swift
//  ExtractInteract
//
//  Loading, outline editing, saving and menu commands for the viewer.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "NativeDocumentViewer")

extension NativePDFDocumentViewer {
    // MARK: - Actions
    // Only after a successful flush. A failed replacement and a cancelled
    // password prompt both leave the viewer without its previous document.
    private func discardDocumentCaches() {
        tools.imagePreScanTask?.cancel()
        tools.imagePreScanTask = nil
        tools.textPreScanTask?.cancel()
        tools.textPreScanTask = nil
        tools.figureImagePrewarmTask?.cancel()
        tools.figureImagePrewarmTask = nil
        docState.searchPrewarmTask?.cancel()
        docState.searchPrewarmTask = nil
        search.prewarmPercent = nil
        docState.initialAnnotationScanTask?.cancel()
        docState.initialAnnotationScanTask = nil
        docState.handoutDetectionTask?.cancel()
        docState.handoutDetectionTask = nil
        docState.detectedHandout = nil
        sidebar.reloadAnnotationsTask?.cancel()
        sidebar.reloadAnnotationsTask = nil
        if let previous = docState.backgroundDocument {
            docState.backgroundDocument = nil
            Task { await previous.retire() }
        }
        clearSearch()
        if let previous = docState.pdfDocument {
            if previous.isEncrypted {
                search.searchQuery = ""
                sidebar.renameTargetTitle = ""
                sidebar.newSubheadingTitle = ""
                feedback.quickLookURL = nil
                clearShelf()
            }
            PDFImageLayerStore.store(for: previous)?.reset()
        }
        tools.scanLedger = HotspotScanLedger()
        tools.pageHotspots.removeAll()
        tools.ocredPages.removeAll()
        sidebar.outlineNodes = []
        sidebar.notesByPage.removeAll()
        sidebar.pagesWithTextBoxes.removeAll()
        sidebar.pendingNotePages = []
        sidebar.documentAnnotations = []
        tools.activePopoverRecord = nil
        tools.selectedTextAnnotationRecord = nil
    }

    /// - Parameter importedFrom: the presentation or text document that `url` was converted from, when known.
    func loadDocument(for url: URL? = nil, importedFrom: URL? = nil,
                      passwordPrompt: @MainActor (String, Bool) -> String? = PDFPasswordPrompt.promptForPassword) {
        let previous = docState.pdfDocument
        if previous != nil {
            guard prepareToLeaveDocument() else { return }
        }
        let targetURL = (url ?? docState.activeDocumentURL).standardizedFileURL
        let isSwitching = targetURL != docState.activeDocumentURL
        if isSwitching { persistViewerState() }
        discardDocumentCaches()
        if previous != nil {
            docState.primaryPDFView?.window?.undoManager?.removeAllActions()
        }
        defer {
            if docState.pdfDocument == nil, let previous, let canvas = docState.primaryPDFView,
               canvas.document === previous {
                (canvas as? CustomPDFView)?.discardDisplayedContent()
                canvas.document = nil
            }
        }

        /// Makes `targetURL` the document this viewer saves to. Called only once what replaces the old
        /// document is known (a loaded PDF, or nothing at all), never while a conversion is still running,
        /// so the PDF on screen can never be written over a file it was not loaded from.
        func adoptTargetURL() {
            guard isSwitching else { return }
            if previous?.isEncrypted != true { clearShelf() }
            self.docState.hasUnsavedAnnotations = false
            self.docState.hasPendingAnnotationEdits = false
            self.docState.saveErrorMessage = nil
            self.docState.convertedCopyHasSessionEdits = false
            self.docState.activeDocumentURL = targetURL
            self.docState.importSourceURL = nil
            SecurityScopedBookmarkStore.shared.saveBookmark(for: targetURL)

            // Update standalone window title, represented URL and the open-window registry
            if !isEmbedded, let win = docState.primaryPDFView?.window {
                win.representedURL = targetURL
                win.title = targetURL.lastPathComponent
                PDFDocumentWindowManager.shared.viewerWindow(win, didSwitchTo: targetURL)
            }
        }

        if !PDFFileIdentifier.isPDF(targetURL) {
            adoptTargetURL()
            self.docState.pdfDocument = nil
            self.docState.loadErrorMessage = "Only PDF documents are supported."
            return
        }
        guard let doc = PDFDocument(url: targetURL) else {
            adoptTargetURL()
            self.docState.pdfDocument = nil
            self.docState.loadErrorMessage = FileManager.default.fileExists(atPath: targetURL.path)
                ? "The file is damaged or is not a PDF that can be read."
                : "The file is no longer at \(targetURL.path)."
            return
        }
        // A password-protected PDF is unlocked in memory only; the file on disk is not changed.
        if doc.isEncrypted, let identity = PDFBackgroundDocument.diskIdentity(for: targetURL) {
            PDFBackgroundDocument.discardLegacyScan(identity: identity, in: PDFBackgroundDocument.defaultCacheFolder)
        }
        var acceptedPassword: String? = nil
        if doc.isLocked && !doc.unlock(withPassword: "") {
            var wrongPasswordEntered = false
            while doc.isLocked {
                guard let password = passwordPrompt(targetURL.lastPathComponent, wrongPasswordEntered) else {
                    adoptTargetURL()
                    self.docState.pdfDocument = nil
                    self.docState.loadErrorMessage = "This PDF is password-protected. Choose Try Again to enter the password."
                    return
                }
                wrongPasswordEntered = !doc.unlock(withPassword: password)
                if !wrongPasswordEntered { acceptedPassword = password }
            }
        }
        _ = PDFImageLayerStore.configureDocument(doc, sourceURL: targetURL)
        adoptTargetURL()
        self.docState.loadErrorMessage = nil
        self.docState.savingStatusText = nil
        self.docState.dirtyAnnotationPages.removeAll()
        self.docState.dirtyRotationPages.removeAll()
        self.docState.hasPendingOutlineEdits = false
        self.docState.pdfDocument = doc
        docState.saveLedger.knownStamp = PDFDocumentSaver.DiskStamp(of: targetURL)
        docState.saveLedger.conflictPending = false
        self.docState.backgroundDocument = PDFBackgroundDocument(url: targetURL, password: acceptedPassword)
        // Pick up where the reader left this file: bookmarks, page and view settings travel with it.
        let remembered = ViewerDocumentStateStore.load(for: targetURL)
        self.docState.bookmarkedPages = Set(remembered.bookmarkedPages.filter { $0 >= 0 && $0 < doc.pageCount })
        let initialPage = requestedPageIndex ?? remembered.lastPageIndex ?? 0
        let startPage = min(max(0, initialPage), max(0, doc.pageCount - 1))
        if requestedPageIndex != nil {
            DispatchQueue.main.async { self.requestedPageIndex = nil }
        }
        self.docState.totalPages = doc.pageCount
        self.docState.currentPageIndex = startPage
        self.docState.pageInputText = "\(startPage + 1)"
        refreshWindowToolbarLayout()
        if let continuous = remembered.isContinuousScroll { self.tools.isContinuousScroll = continuous }
        self.sidebar.restoreSidebarPreference(remembered.isSidebarVisible ?? true)
        if let figures = remembered.showsFigureBoxes { self.tools.isImageHotspotsVisible = figures }
        if let textBlocks = remembered.showsTextBlocks { self.tools.isTextHotspotsVisible = textBlocks }
        
        // Parse Outline
        if let root = doc.outlineRoot {
            self.sidebar.outlineNodes = parseOutlineChildren(of: root, doc: doc)
            if !self.sidebar.outlineNodes.isEmpty {
                self.sidebar.sidebarMode = .outline
            } else {
                self.sidebar.sidebarMode = .thumbnails
            }
        } else {
            self.sidebar.sidebarMode = .thumbnails
        }
        if let rememberedMode = remembered.sidebarMode.flatMap(ViewerSidebarMode.init(rawValue:)), rememberedMode != .results,
           rememberedMode != .outline || !self.sidebar.outlineNodes.isEmpty {
            self.sidebar.sidebarMode = rememberedMode
        }
        // The PDF view may already exist (a document dropped onto an open window): move it as well.
        if startPage > 0, let page = doc.page(at: startPage) {
            DispatchQueue.main.async {
                guard self.docState.pdfDocument === doc else { return }
                self.docState.primaryPDFView?.go(to: page)
            }
        }
        
        loadHotspotsForCurrentPage()
        // Straight away for small PDFs; for large 3,000+ page PDFs load startPage immediately and scan /Annots off-main.
        if doc.pageCount <= 60 {
            reloadDocumentAnnotationsNow()
        } else {
            refreshNotes(pages: [startPage])
            let bgForNotes = docState.backgroundDocument
            docState.initialAnnotationScanTask = Task(priority: .utility) { @MainActor [weak doc] in
                defer {
                    if let doc, self.docState.pdfDocument === doc {
                        self.docState.initialAnnotationScanTask = nil
                    }
                }
                guard let discovered = await bgForNotes?.annotatedPageIndices(),
                      !Task.isCancelled,
                      let doc, self.docState.pdfDocument === doc,
                      !discovered.isEmpty else { return }
                self.refreshNotes(pages: discovered)
            }
        }

        if let background = docState.backgroundDocument,
           search.isSearchVisible || !PDFBackgroundDocument.deferSearchUntilFind(pageCount: doc.pageCount) {
            startSearchPrewarm(background, delayed: true)
        }

        // Detect Handout Grid
        docState.handoutDetectionTask?.cancel()
        self.docState.detectedHandout = nil
        // Read from the background copy, off the main thread; it is already unlocked with the password
        // given here, so a protected file is neither copied nor asked about twice.
        let background = docState.backgroundDocument
        docState.handoutDetectionTask = Task(priority: .utility) { @MainActor [weak doc] in
            // Yield briefly so current-page hotspot detection always runs first on the background document actor.
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, doc != nil, self.docState.pdfDocument === doc else { return }
            guard let result = await background?.detectHandoutGrid(),
                  !Task.isCancelled, self.docState.pdfDocument === doc else { return }
            self.docState.detectedHandout = result
        }
    }
    
    func parseOutlineChildren(of parent: PDFOutline, doc: PDFDocument) -> [TOCItemNode] {
        var items: [TOCItemNode] = []
        for i in 0..<parent.numberOfChildren {
            guard let child = parent.child(at: i) else { continue }
            let title = child.label ?? "Untitled"
            var targetPageIndex: Int? = nil
            var destPoint: CGPoint? = nil
            if let dest = child.destination, let page = dest.page {
                targetPageIndex = doc.index(for: page)
                if dest.point.x < 50000 && dest.point.y < 50000 {
                    destPoint = dest.point
                }
            } else if let action = child.action as? PDFActionGoTo, let page = action.destination.page {
                targetPageIndex = doc.index(for: page)
                if action.destination.point.x < 50000 && action.destination.point.y < 50000 {
                    destPoint = action.destination.point
                }
            }
            let subChildren = parseOutlineChildren(of: child, doc: doc)
            items.append(TOCItemNode(title: title, pageIndex: targetPageIndex, destinationPoint: destPoint, children: subChildren))
        }
        return items
    }
    
    func jumpToOutlineDestination(node: TOCItemNode) {
        guard let p = node.pageIndex, let doc = docState.pdfDocument, p >= 0, p < doc.pageCount, let page = doc.page(at: p) else { return }
        self.docState.currentPageIndex = p
        self.docState.pageInputText = "\(p + 1)"
        
        if let pt = node.destinationPoint, pt.y < 50000 && pt.x < 50000 {
            let dest = PDFDestination(page: page, at: pt)
            docState.primaryPDFView?.go(to: dest)
        } else {
            let pageBounds = page.bounds(for: docState.primaryPDFView?.displayBox ?? .mediaBox)
            let topDest = PDFDestination(page: page, at: CGPoint(x: 0, y: pageBounds.height))
            docState.primaryPDFView?.go(to: topDest)
        }
        
        if tools.isSmartFitActive {
            (docState.primaryPDFView as? CustomPDFView)?.applySmartScale(for: page, animated: false)
        }
    }
    
    func smartDetectViewerTOC() {
        // Headings are read from the private background copy: scanning every page of the document on
        // screen would block the main thread, and that document must not be touched from any other thread.
        guard let doc = docState.pdfDocument, let background = docState.backgroundDocument else { return }
        showToast("Detecting headings…")
        Task { @MainActor in
            guard let result = await background.detectTableOfContents() else {
                showToast("Headings could not be read from this document.")
                return
            }
            // The user may have switched files, or the page list changed, while the scan ran.
            guard docState.pdfDocument === doc else { return }
            guard result.pageCount == doc.pageCount else {
                showToast("The document changed while headings were detected. Try again.")
                return
            }
            let items = result.items
            guard !items.isEmpty else {
                showToast("No prominent headings found in this document.")
                return
            }
            self.sidebar.outlineNodes = convertTOCItemsToNodes(items)
            _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: items, prepareForFileWrite: false)
            scheduleAutoSave(outlineOnly: true)
            showToast("✓ Detected \(items.count) headings! (Auto-saved)")
        }
    }
    
    private func smartTitleForCurrentPage() -> String {
        let fallback = "Page \(docState.currentPageIndex + 1)"
        if let sel = docState.primaryPDFView?.currentSelection?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           sel.count >= 2 && sel.count <= 90 {
            let oneLine = sel.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            if !oneLine.isEmpty { return oneLine }
        }
        if let page = docState.pdfDocument?.page(at: docState.currentPageIndex),
           let detected = PDFOutlineEngine.shared.detectHeading(on: page, pageNumber: docState.currentPageIndex + 1) {
            return detected
        }
        return fallback
    }

    func addViewerHeadingManually() {
        let title = smartTitleForCurrentPage()
        let newNode = TOCItemNode(title: title, pageIndex: docState.currentPageIndex, level: 0, children: [])
        sidebar.outlineNodes.append(newNode)
        if let doc = docState.pdfDocument {
            let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
            _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
            scheduleAutoSave(outlineOnly: true)
        }
        showToast("Added bookmark \"\(title)\"")
    }
    
    func beginRenameOutlineNode(_ node: TOCItemNode) {
        sidebar.renameTargetNodeId = node.id
        sidebar.renameTargetTitle = node.title
        sidebar.showRenameAlert = true
    }
    
    func commitRename() {
        guard let targetId = sidebar.renameTargetNodeId, !sidebar.renameTargetTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let newTitle = sidebar.renameTargetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        
        func updateTitle(in list: inout [TOCItemNode]) -> Bool {
            for i in 0..<list.count {
                if list[i].id == targetId {
                    list[i].title = newTitle
                    return true
                }
                var childs = list[i].children
                if updateTitle(in: &childs) {
                    list[i].children = childs
                    return true
                }
            }
            return false
        }
        
        if updateTitle(in: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Renamed heading to \"\(newTitle)\"")
        }
        sidebar.renameTargetNodeId = nil
        sidebar.renameTargetTitle = ""
    }
    
    func beginAddSubheading(to parentId: UUID) {
        sidebar.addSubheadingTargetNodeId = parentId
        sidebar.newSubheadingTitle = ""
        sidebar.showAddSubheadingAlert = true
    }
    
    func commitAddSubheading() {
        guard let parentId = sidebar.addSubheadingTargetNodeId else { return }
        let title = sidebar.newSubheadingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Subheading" : sidebar.newSubheadingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        
        func appendChild(to list: inout [TOCItemNode]) -> Bool {
            for i in 0..<list.count {
                if list[i].id == parentId {
                    let newChild = TOCItemNode(title: title, pageIndex: docState.currentPageIndex, level: list[i].level + 1, children: [])
                    list[i].children.append(newChild)
                    return true
                }
                var childs = list[i].children
                if appendChild(to: &childs) {
                    list[i].children = childs
                    return true
                }
            }
            return false
        }
        
        if appendChild(to: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Added subheading \"\(title)\"")
        }
        sidebar.addSubheadingTargetNodeId = nil
        sidebar.newSubheadingTitle = ""
    }
    
    func insertHeadingAfter(nodeId: UUID) {
        let title = smartTitleForCurrentPage()
        func insertAfter(in list: inout [TOCItemNode]) -> Bool {
            if let idx = list.firstIndex(where: { $0.id == nodeId }) {
                let newNode = TOCItemNode(title: title, pageIndex: docState.currentPageIndex, level: list[idx].level, children: [])
                list.insert(newNode, at: idx + 1)
                return true
            }
            for i in 0..<list.count {
                var childs = list[i].children
                if insertAfter(in: &childs) {
                    list[i].children = childs
                    return true
                }
            }
            return false
        }
        
        if insertAfter(in: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Added heading \"\(title)\"")
        }
    }
    
    func promoteOutlineNode(nodeId: UUID) {
        if TOCItemNode.promote(nodeId: nodeId, in: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Promoted heading")
        }
    }
    
    func demoteOutlineNode(nodeId: UUID) {
        if TOCItemNode.demote(nodeId: nodeId, in: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Indented heading under previous section")
        }
    }
    
    func deleteOutlineNode(nodeId: UUID) {
        func removeNode(from list: inout [TOCItemNode]) -> Bool {
            if let idx = list.firstIndex(where: { $0.id == nodeId }) {
                list.remove(at: idx)
                return true
            }
            for i in 0..<list.count {
                var childs = list[i].children
                if removeNode(from: &childs) {
                    list[i].children = childs
                    return true
                }
            }
            return false
        }
        if removeNode(from: &sidebar.outlineNodes) {
            if let doc = docState.pdfDocument {
                let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
                _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
                scheduleAutoSave(outlineOnly: true)
            }
            showToast("✓ Deleted heading")
        }
    }
    
    // MARK: - Native Document Saving & Preview Sync
    /// How long the document has to be left alone after an edit before it is saved in the background.
    /// Saving also happens when the window or the app is deactivated, when the document is closed or
    /// replaced, and when the app quits.
    static let autoSaveIdleSeconds: UInt64 = 10

    func scheduleAutoSave(
        outlineOnly: Bool = false,
        figureOnly: Bool = false,
        annotationPage: Int? = nil,
        rotationPage: Int? = nil
    ) {
        docState.hasUnsavedAnnotations = true
        if outlineOnly {
            docState.hasPendingOutlineEdits = true
        }
        if let rotationPage {
            docState.dirtyRotationPages.insert(rotationPage)
        }
        if let annotationPage {
            docState.dirtyAnnotationPages.insert(annotationPage)
        }
        if !outlineOnly && !figureOnly {
            docState.hasPendingAnnotationEdits = true
            if annotationPage == nil && rotationPage == nil {
                if let doc = docState.pdfDocument, let pv = docState.primaryPDFView {
                    for p in pv.visiblePages {
                        let idx = doc.index(for: p)
                        if idx != NSNotFound { docState.dirtyAnnotationPages.insert(idx) }
                    }
                } else {
                    docState.dirtyAnnotationPages.insert(docState.currentPageIndex)
                }
                docState.dirtyAnnotationPages.formUnion(sidebar.notesByPage.keys)
                docState.dirtyAnnotationPages.formUnion(sidebar.pagesWithTextBoxes)
            }
        }
        docState.saveLedger.editGeneration += 1
        if isShowingConvertedCopy && !docState.convertedCopyHasSessionEdits {
            docState.convertedCopyHasSessionEdits = true
            showToast("Edits are kept in a temporary converted copy. Press ⌘S to save a PDF.")
        }
        armAutoSaveTimer()
    }

    private func armAutoSaveTimer() {
        docState.autoSaveTask?.cancel()
        docState.autoSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.autoSaveIdleSeconds * 1_000_000_000)
            guard !Task.isCancelled, docState.hasUnsavedAnnotations else { return }
            autoSaveInBackground()
        }
    }

    /// Saves pending edits without holding up the window: the document is serialized off the main thread
    /// using lightweight dirty-page snapshots, and deferred while menus or gestures are active.
    func autoSaveInBackground() {
        if RunLoop.current.currentMode == .eventTracking {
            armAutoSaveTimer()
            return
        }
        if let custom = docState.primaryPDFView as? CustomPDFView {
            if custom.isActivelyScrolling || custom.overlayView?.isDraggingImageItem == true {
                armAutoSaveTimer()
                return
            }
            if custom.overlayView?.inlineTextView != nil || custom.overlayView?.isPresentingTextRefusalSheet == true {
                armAutoSaveTimer()
                return
            }
        }
        performAsyncSave(showFeedback: false)
    }

    private func captureDocumentChanges(_ doc: PDFDocument) -> PDFDocumentSaver.BackgroundDocumentMutationPlan? {
        let pendingOutline = docState.hasPendingOutlineEdits || PDFOutlineEngine.hasPendingOutlineWrite(on: doc)
        let outlineItems: [PDFTOCItem]? = pendingOutline ? flattenOutlineNodes(sidebar.outlineNodes) : nil
        return PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: doc,
            sourceURL: docState.activeDocumentURL,
            password: docState.backgroundDocument?.password,
            dirtyAnnotationPages: docState.dirtyAnnotationPages,
            dirtyRotationPages: docState.dirtyRotationPages,
            outlineItems: outlineItems
        )
    }

    /// Returns the new worker's completion when a save starts. A queued or
    /// refused request doesn't start another write.
    @discardableResult
    func performAsyncSave(showFeedback: Bool) -> Task<Void, Never>? {
        guard let doc = docState.pdfDocument,
              !docState.saveLedger.conflictPending,
              (docState.primaryPDFView as? CustomPDFView)?.overlayView?.isPresentingTextRefusalSheet != true else { return nil }
        if !docState.hasUnsavedAnnotations {
            if showFeedback && !docState.saveLedger.inFlight {
                showToast("Saved PDF.")
            } else if showFeedback {
                docState.saveLedger.pendingSaveFeedback = true
            }
            return nil
        }
        docState.autoSaveTask?.cancel()
        docState.autoSaveTask = nil
        // One background save at a time; queue follow-up saves (especially manual ⌘S) until it finishes.
        if docState.saveLedger.inFlight {
            if showFeedback {
                docState.saveLedger.pendingSaveFeedback = true
            } else if docState.saveLedger.pendingSaveFeedback == nil {
                docState.saveLedger.pendingSaveFeedback = false
            }
            return nil
        }
        let url = docState.activeDocumentURL
        guard PDFFileIdentifier.isPDF(url) else { return nil }

        let keepVersion = !isShowingConvertedCopy
            && (docState.lastVersionPreservedAt.map { Date().timeIntervalSince($0) > 600 } ?? true)
        let generation = docState.saveLedger.editGeneration
        let ledger = docState.saveLedger
        let mutationPlan = captureDocumentChanges(doc)
        let prepared: PDFDocumentSaver.PreparedWrite
        do {
            prepared = try PDFDocumentSaver.prepareWrite(
                doc,
                to: url,
                onlyIfUnchangedSince: ledger.knownStamp,
                keepingEarlierVersion: keepVersion,
                hasPendingNonFigureEdits: docState.hasPendingAnnotationEdits,
                backgroundMutationPlan: mutationPlan,
                onSwapped: { newStamp in
                    ledger.recordInFlightSwapped(for: url, stamp: newStamp)
                }
            )
        } catch {
            reportAutoSaveFailure(error, showFeedback: showFeedback)
            return nil
        }
        let saveID = ledger.recordInFlightStart(for: url)
        if showFeedback {
            docState.savingStatusText = "Saving…"
        }

        return Task { @MainActor in
            do {
                let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)
                guard ledger.inFlightID == saveID else { return }
                ledger.clearInFlight()
                if docState.savingStatusText == "Saving…" {
                    docState.savingStatusText = nil
                }
                let queuedFeedback = ledger.pendingSaveFeedback
                ledger.pendingSaveFeedback = nil

                // The viewer may have moved on to another file while this was writing.
                guard docState.activeDocumentURL == url else { return }
                if case .written(let stamp) = outcome {
                    if prepared.keepsEarlierVersion { docState.lastVersionPreservedAt = Date() }
                    docState.saveLedger.knownStamp = stamp
                    docState.saveErrorMessage = nil
                    if docState.saveLedger.editGeneration == generation {
                        docState.hasUnsavedAnnotations = false
                        docState.hasPendingAnnotationEdits = false
                        docState.dirtyAnnotationPages.removeAll()
                        docState.dirtyRotationPages.removeAll()
                        docState.hasPendingOutlineEdits = false
                        PDFOutlineEngine.clearPendingOutlineWrite(on: doc)
                    }
                    self.syncStoresAfterSave(document: doc, savedURL: url, wasFullRewrite: prepared.isFullRewrite)
                    if showFeedback {
                        showToast("Saved PDF.")
                    }
                }
                if let queued = queuedFeedback {
                    performAsyncSave(showFeedback: queued)
                } else if docState.hasUnsavedAnnotations && docState.autoSaveTask == nil {
                    armAutoSaveTimer()
                }
            } catch {
                guard ledger.inFlightID == saveID else { return }
                ledger.clearInFlight()
                if docState.savingStatusText == "Saving…" {
                    docState.savingStatusText = nil
                }
                ledger.pendingSaveFeedback = nil
                guard docState.activeDocumentURL == url else { return }
                reportAutoSaveFailure(error, showFeedback: showFeedback)
            }
        }
    }

    private func reportAutoSaveFailure(_ error: Error, showFeedback: Bool = false) {
        if case PDFDocumentSaver.SaveError.changedOnDisk = error {
            askWhatToDoAboutExternalChange()
            return
        }
        let isFirstFailure = (docState.saveErrorMessage == nil)
        docState.saveErrorMessage = error.localizedDescription
        if showFeedback || isFirstFailure {
            showToast("⚠️ Not saved: \(error.localizedDescription)")
        }
    }

    /// Another app changed the open file after it was loaded here. Saving stops until the user decides,
    /// because either version could be lost.
    func askWhatToDoAboutExternalChange() {
        guard !docState.saveLedger.conflictPending else { return }
        docState.saveLedger.conflictPending = true
        docState.autoSaveTask?.cancel()
        docState.autoSaveTask = nil

        let name = documentDisplayURL.lastPathComponent
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(name)” was changed by another app."
        alert.informativeText = "Your edits here are not saved yet. Save a Copy keeps your version as a new file and then shows the other version. Reload shows the other version and discards your edits. Overwrite replaces the other version with yours (it is kept as an earlier version)."
        alert.addButton(withTitle: "Save a Copy…")
        alert.addButton(withTitle: "Reload")
        alert.addButton(withTitle: "Overwrite")
        alert.buttons[2].hasDestructiveAction = true

        let apply: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn:
                saveCopyAs { saved in
                    if saved {
                        docState.saveLedger.conflictPending = false
                        reloadFromDisk()
                    } else {
                        // Nothing was kept yet: ask again rather than leave edits that can never save.
                        docState.saveLedger.conflictPending = false
                        askWhatToDoAboutExternalChange()
                    }
                }
            case .alertSecondButtonReturn:
                docState.saveLedger.conflictPending = false
                reloadFromDisk()
            case .alertThirdButtonReturn:
                docState.saveLedger.conflictPending = false
                docState.saveLedger.knownStamp = PDFDocumentSaver.DiskStamp(of: docState.activeDocumentURL)
                // What the other app wrote is kept as an earlier version before it is replaced.
                docState.lastVersionPreservedAt = nil
                docState.hasPendingAnnotationEdits = true
                commitAnnotationsToDisk(showFeedback: true, replacingExternalRevision: true)
            default:
                docState.saveLedger.conflictPending = false
            }
        }
        if let window = docState.primaryPDFView?.window {
            alert.beginSheetModal(for: window, completionHandler: apply)
        } else {
            apply(alert.runModal())
        }
    }

    func debouncedReloadAnnotations(page: Int?) {
        // Noted now, so a page is not forgotten when a later request replaces this one's timer.
        if let page {
            sidebar.pendingNotePages?.insert(page)
        } else {
            sidebar.pendingNotePages = nil
        }
        sidebar.reloadAnnotationsTask?.cancel()
        sidebar.reloadAnnotationsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000) // 400ms debounce
            guard !Task.isCancelled else { return }
            reloadDocumentAnnotations(page: page)
        }
    }

    /// Zero-Freeze Split Autosave on app deactivation / window switch (`⌘Tab`):
    /// - Incremental figure/text-layer edits flush immediately (< 1 ms APFS-clone snapshot on `@MainActor`).
    /// - Annotation/outline full rewrites stay deferred to the idle autosave timer (or explicit `⌘S`/Close/Quit)
    ///   so switching away with `⌘Tab` never blocks the main thread with a multi-hundred-MB `PDFDocument.write`.
    func autoSaveOnDeactivationIfIncremental() {
        guard docState.hasUnsavedAnnotations, let doc = docState.pdfDocument else { return }
        if !docState.hasPendingAnnotationEdits
            && !PDFOutlineEngine.hasPendingOutlineWrite(on: doc)
            && !isShowingConvertedCopy {
            autoSaveInBackground()
        } else if docState.autoSaveTask == nil {
            armAutoSaveTimer()
        }
    }

    /// Commits any in-progress inline text editing before disk saves, Preview handoff, or export.
    func flushActiveInlineTextEditing() {
        if let ov = (docState.primaryPDFView as? CustomPDFView)?.overlayView, ov.inlineTextView != nil {
            ov.endInlineEditing(commit: true)
        }
    }

    private var hasPendingSaveDecision: Bool {
        docState.saveLedger.conflictPending ||
        (docState.primaryPDFView as? CustomPDFView)?.overlayView?.isPresentingTextRefusalSheet == true
    }

    /// Replacing a document is safe only when the live editor and pending saves
    /// have both finished. Committing text can itself present a refusal sheet.
    func prepareToLeaveDocument(closing: Bool = false) -> Bool {
        guard !hasPendingSaveDecision else { return false }
        flushActiveInlineTextEditing()
        guard !hasPendingSaveDecision else { return false }
        if docState.hasUnsavedAnnotations {
            commitAnnotationsToDisk(showFeedback: true, closing: closing)
        }
        return !docState.hasUnsavedAnnotations && !hasPendingSaveDecision
    }

    func canExportCopy(to url: URL) -> Bool {
        guard !PDFDocumentSaver.sameFile(docState.activeDocumentURL, url) else {
            showToast("Choose a different file to keep the open PDF intact.")
            return false
        }
        return true
    }

    /// Writes pending edits to disk now, on this thread. Used when the file must be current before the
    /// next thing happens: ⌘S, closing, quitting, switching files, handing the file to another app.
    ///
    /// - Parameter closing: the viewer is going away, so nobody can be asked what to do about a file that
    ///   another app changed. The edits are then saved as a separate file next to it instead.
    func commitAnnotationsToDisk(showFeedback: Bool = false, closing: Bool = false, replacingExternalRevision: Bool = false) {
        flushActiveInlineTextEditing()
        guard let doc = docState.pdfDocument else { return }
        docState.autoSaveTask?.cancel()
        docState.autoSaveTask = nil
        let targetWriteURL = docState.activeDocumentURL
        // Only ever write PDF data to a PDF; anything else is a file the document was converted from.
        guard PDFFileIdentifier.isPDF(targetWriteURL) else {
            docState.saveErrorMessage = PDFDocumentSaver.SaveError.notAPDF(targetWriteURL.lastPathComponent).localizedDescription
            return
        }
        guard !hasPendingSaveDecision else { return }
        // Before the first save of a session, and at most every ten minutes after that, keep what is on
        // disk as an earlier version, so a save can be undone with Document ▸ Revert to Earlier Version.
        // Handed into `prepareWrite` so it only runs after validation & conflict checks succeed.
        let keepVersion = !isShowingConvertedCopy
            && (docState.lastVersionPreservedAt.map { Date().timeIntervalSince($0) > 600 } ?? true)
        // Wait for a swap already in progress and supersede older preparations
        // before reading the stamp. No earlier save can land in the gap.
        let reservation = PDFDocumentSaver.WriteReservation(for: targetWriteURL)
        let ledger = docState.saveLedger
        let effectiveStamp = ledger.effectiveKnownStamp(for: targetWriteURL)
        ledger.knownStamp = effectiveStamp
        if ledger.inFlight {
            ledger.clearInFlight()
            ledger.pendingSaveFeedback = nil
            if docState.savingStatusText == "Saving…" { docState.savingStatusText = nil }
        }
        do {
            // Written beside the original and swapped in only once complete, so a failed or
            // interrupted save leaves the existing file untouched.
            // Keep rotation, figure and outline saves in the same session as
            // annotations. Never replay onto a rejected external revision.
            let tracked = !docState.dirtyAnnotationPages.isEmpty || !docState.dirtyRotationPages.isEmpty
                || docState.hasPendingOutlineEdits || !docState.hasPendingAnnotationEdits
            let replay = !replacingExternalRevision && tracked
                && effectiveStamp != nil && PDFDocumentSaver.DiskStamp(of: targetWriteURL) == effectiveStamp
            let prepared = try PDFDocumentSaver.prepareWrite(
                doc,
                to: targetWriteURL,
                onlyIfUnchangedSince: effectiveStamp,
                keepingEarlierVersion: keepVersion,
                hasPendingNonFigureEdits: docState.hasPendingAnnotationEdits,
                backgroundMutationPlan: replay ? captureDocumentChanges(doc) : nil,
                reservation: reservation
            )
            if case .written(let newStamp) = try PDFDocumentSaver.completeWrite(prepared) {
                if keepVersion { docState.lastVersionPreservedAt = Date() }
                docState.saveLedger.knownStamp = newStamp
            } else {
                // The newer operation did not necessarily reach disk.
                throw PDFDocumentSaver.SaveError.couldNotWrite(targetWriteURL.lastPathComponent)
            }
            docState.hasUnsavedAnnotations = false
            docState.hasPendingAnnotationEdits = false
            docState.dirtyAnnotationPages.removeAll()
            docState.dirtyRotationPages.removeAll()
            docState.hasPendingOutlineEdits = false
            docState.saveErrorMessage = nil
            syncStoresAfterSave(document: doc, savedURL: targetWriteURL, wasFullRewrite: prepared.isFullRewrite)
            if showFeedback {
                showToast("Saved PDF.")
            }
        } catch PDFDocumentSaver.SaveError.changedOnDisk {
            if closing {
                saveEditsBesideChangedFile(doc)
            } else {
                askWhatToDoAboutExternalChange()
            }
        } catch {
            let isFirstFailure = (docState.saveErrorMessage == nil)
            docState.saveErrorMessage = error.localizedDescription
            if showFeedback || isFirstFailure {
                showToast("⚠️ Not saved: \(error.localizedDescription)")
            }
        }
    }

    /// Last resort when the viewer closes over a file another app has changed: the other app's version
    /// stays where it is, and this viewer's edits go to a new file beside it.
    private func saveEditsBesideChangedFile(_ doc: PDFDocument) {
        let original = documentDisplayURL
        let base = original.deletingPathExtension().lastPathComponent
        let wanted = original.deletingLastPathComponent()
            .appendingPathComponent("\(base) (unsaved edits).pdf")
        let copy = OutputNaming.availableURL(for: wanted)
        do {
            try PDFDocumentSaver.write(doc, to: copy)
            docState.hasUnsavedAnnotations = false
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "“\(original.lastPathComponent)” was changed by another app."
            alert.informativeText = "Your edits were saved as “\(copy.lastPathComponent)” next to it, and the other version was left as it is."
            alert.runModal()
        } catch {
            let panel = NSSavePanel()
            panel.title = "Save Edits to New PDF"
            panel.prompt = "Save"
            panel.nameFieldStringValue = "\(base) (unsaved edits).pdf"
            panel.directoryURL = original.deletingLastPathComponent()
            panel.allowedContentTypes = [.pdf]
            panel.message = "“\(original.lastPathComponent)” was changed by another app. Choose where to keep your edits."
            if panel.runModal() == .OK, let targetURL = panel.url {
                guard canExportCopy(to: targetURL) else { return }
                do {
                    try PDFDocumentSaver.write(doc, to: targetURL, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: targetURL))
                    docState.hasUnsavedAnnotations = false
                    return
                } catch let saveError {
                    log.error("Could not save edits to chosen file")
                    docState.saveErrorMessage = saveError.localizedDescription
                }
            } else {
                log.error("Could not save edits beside a changed file")
                docState.saveErrorMessage = error.localizedDescription
            }
        }
    }

    /// Carries out a command chosen from the menu bar's Document menu.
    func performMenuCommand(_ command: ViewerCommand) {
        let pdfView = docState.primaryPDFView as? CustomPDFView
        switch command {
        case .save: saveDocument()
        case .saveCopy: saveCopyAs()
        case .openInPreview: openInApplePreview()
        case .find: toggleSearch()
        case .toggleSidebar:
            withAnimation(.easeInOut(duration: 0.18)) { sidebar.isSidebarVisible.toggle() }
        case .toggleContinuousScroll: tools.isContinuousScroll.toggle()
        case .toggleMarkupToolbar: toggleMarkupToolbar()
        case .zoomIn:
            tools.isSmartFitActive = false
            docState.primaryPDFView?.zoomIn(nil)
        case .zoomOut:
            tools.isSmartFitActive = false
            docState.primaryPDFView?.zoomOut(nil)
        case .smartFit:
            tools.isSmartFitActive = true
            pdfView?.applySmartScale(animated: true)
        case .fitToWidth:
            tools.isSmartFitActive = false
            pdfView?.fitToWidth(animated: true)
        case .goBack:
            // PDFKit keeps the history of jumps made through links, the outline and search.
            if docState.primaryPDFView?.canGoBack == true { docState.primaryPDFView?.goBack(nil) } else { NSSound.beep() }
        case .goForward:
            if docState.primaryPDFView?.canGoForward == true { docState.primaryPDFView?.goForward(nil) } else { NSSound.beep() }
        case .printDocument:
            docState.primaryPDFView?.print(with: NSPrintInfo.shared, autoRotate: true)
        case .revertToEarlierVersion: presentRevertPicker()
        case .share:
            // Share the file as it is on disk, so write pending edits first.
            guard prepareToLeaveDocument() else { return }
            if let anchor = docState.primaryPDFView {
                let picker = NSSharingServicePicker(items: [docState.activeDocumentURL])
                picker.show(relativeTo: NSRect(x: anchor.bounds.midX, y: anchor.bounds.maxY - 1, width: 1, height: 1), of: anchor, preferredEdge: .minY)
            }
        case .previousPage: goToPage(docState.currentPageIndex - 1)
        case .nextPage: goToPage(docState.currentPageIndex + 1)
        case .rotateLeft: rotateCurrentPage(clockwise: false)
        case .rotateRight: rotateCurrentPage(clockwise: true)
        case .toggleBookmark: toggleBookmarkForCurrentPage()
        case .highlight: triggerHighlightOrToggleHighlighter()
        case .underline: triggerUnderlineOrToggleUnderliner()
        case .stickyNote: toggleStickyNoteMode()
        case .textBox: toggleTextBoxMode()
        case .snip: toggleSnipMode()
        case .toggleLoupe:
            tools.isLoupeActive.toggle()
            showToast(tools.isLoupeActive ? "🔍 2.5× Loupe Active" : "Loupe Off")
        case .toggleFigureBoxes:
            tools.isImageHotspotsVisible.toggle()
            showToast(tools.isImageHotspotsVisible ? "🖼️ Figure Hotspots On" : "Figure Hotspots Off")
        case .toggleTextBlocks: toggleTextHotspots()
        case .copyPageImage: copyCurrentSlideHD()
        case .copyPageText: copyCurrentSlideText()
        }
    }

    // MARK: - Earlier versions

    /// Throws away what is in memory and shows the file as it is on disk now.
    func reloadFromDisk() {
        docState.autoSaveTask?.cancel()
        docState.autoSaveTask = nil
        docState.hasUnsavedAnnotations = false
        docState.saveErrorMessage = nil
        SlideThumbnailCache.shared.clear()
        loadDocument(for: docState.activeDocumentURL)
    }

    /// Lets the user pick one of the file's earlier versions and puts it back.
    func presentRevertPicker() {
        let url = docState.activeDocumentURL
        let displayName = documentDisplayURL.lastPathComponent

        enum RevertSource: Sendable {
            case revision(Int) // savesBack prior to any pre-revert flush
            case backup(PDFDocumentSaver.AppBackup)
            case sessionOriginal(PDFDocumentSaver.AppBackup)
            case systemVersion(URL)
        }
        struct RevertChoice: Sendable {
            let title: String
            let source: RevertSource
        }

        Task { @MainActor in
            let choices: [RevertChoice] = await Task.detached(priority: .userInitiated) {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .medium

                var built: [RevertChoice] = []
                if let pinned = PDFDocumentSaver.sessionOriginalBackup(of: url) {
                    built.append(RevertChoice(
                        title: "Original before this session (\(formatter.string(from: pinned.date)))",
                        source: .sessionOriginal(pinned)
                    ))
                }
                for revision in PDFDocumentSaver.earlierRevisions(of: url) {
                    let title: String
                    switch revision.savesBack {
                    case 1: title = "Before the last save"
                    case 2: title = "Before the last 2 saves"
                    default: title = "Before the last \(revision.savesBack) saves"
                    }
                    built.append(RevertChoice(title: title, source: .revision(revision.savesBack)))
                }
                for backup in PDFDocumentSaver.appBackups(of: url) {
                    built.append(RevertChoice(
                        title: "Backup from \(formatter.string(from: backup.date))",
                        source: .backup(backup)
                    ))
                }
                for version in PDFDocumentSaver.earlierVersions(of: url) {
                    let when = version.modificationDate.map(formatter.string(from:)) ?? "Unknown date"
                    built.append(RevertChoice(title: "Version from \(when)", source: .systemVersion(version.url)))
                }
                return built
            }.value

            guard self.docState.activeDocumentURL == url else { return }
            guard !choices.isEmpty else {
                showToast("There are no earlier versions of this file yet")
                return
            }

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Revert “\(displayName)” to an earlier version?"
            alert.informativeText = "The file is replaced by the version you choose. What it contains now is kept as a backup first, so you can come back."
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
            for choice in choices {
                popup.addItem(withTitle: choice.title)
            }
            alert.accessoryView = popup
            alert.addButton(withTitle: "Revert")
            alert.addButton(withTitle: "Cancel")

            let apply: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .alertFirstButtonReturn, choices.indices.contains(popup.indexOfSelectedItem) else { return }
                let preCommitStamp = PDFDocumentSaver.DiskStamp(of: url)
                // Edits not yet written are part of "what it contains now": save them so they are kept too.
                guard prepareToLeaveDocument() else { return }
                let didAppendSave = (PDFDocumentSaver.DiskStamp(of: url) != preCommitStamp)
                let chosen = choices[popup.indexOfSelectedItem]
                do {
                    switch chosen.source {
                    case .revision(let savesBack):
                        let targetSavesBack = didAppendSave ? (savesBack + 1) : savesBack
                        let updatedRevisions = PDFDocumentSaver.earlierRevisions(of: url)
                        guard let resolved = updatedRevisions.first(where: { $0.savesBack == targetSavesBack }) else {
                            throw PDFDocumentSaver.SaveError.couldNotWrite(displayName)
                        }
                        try PDFDocumentSaver.restore(resolved, of: url)
                    case .backup(let backup), .sessionOriginal(let backup):
                        try PDFDocumentSaver.restore(backup, to: url)
                    case .systemVersion(let versionURL):
                        guard let version = PDFDocumentSaver.earlierVersions(of: url).first(where: { $0.url == versionURL }) else {
                            throw PDFDocumentSaver.SaveError.writtenFileIsUnreadable(displayName)
                        }
                        try PDFDocumentSaver.restore(version, to: url)
                    }
                    docState.lastVersionPreservedAt = Date()
                    reloadFromDisk()
                    showToast("✓ Reverted to the earlier version")
                } catch {
                    showToast("⚠️ Could not revert: \(error.localizedDescription)")
                }
            }
            if let window = docState.primaryPDFView?.window {
                alert.beginSheetModal(for: window, completionHandler: apply)
            } else {
                apply(alert.runModal())
            }
        }
    }

    // MARK: - Page operations

    /// Applies a change to the page list, then saves and rebuilds everything that is keyed by page
    /// number (figure boxes, search, thumbnails, the background copy). The file as it was is kept as
    /// an earlier version first.
    func applyPageEdit(goTo newIndex: Int, bookmarks: Set<Int>, message: String, _ edit: (PDFDocument) -> Bool) {
        guard let doc = docState.pdfDocument else { return }
        guard prepareToLeaveDocument() else { return }
        guard edit(doc) else { return }

        let keepVersion = !isShowingConvertedCopy
        do {
            docState.saveLedger.knownStamp = try PDFDocumentSaver.write(
                doc,
                to: docState.activeDocumentURL,
                onlyIfUnchangedSince: docState.saveLedger.knownStamp,
                keepingEarlierVersion: keepVersion
            )
            if keepVersion {
                docState.lastVersionPreservedAt = Date()
            }
        } catch {
            showToast("⚠️ Not saved, change undone: \(error.localizedDescription)")
            reloadFromDisk()
            return
        }

        docState.bookmarkedPages = bookmarks
        docState.totalPages = doc.pageCount
        let target = min(max(0, newIndex), max(0, doc.pageCount - 1))
        docState.currentPageIndex = target
        docState.pageInputText = "\(target + 1)"
        refreshWindowToolbarLayout()
        tools.pageHotspots.removeAll()
        tools.ocredPages.removeAll()
        clearSearch()
        tools.imagePreScanTask?.cancel()
        tools.scanLedger = HotspotScanLedger()
        // Carry the password over, or a protected file would lose scanning and search after a page edit.
        let previousReader = docState.backgroundDocument
        docState.backgroundDocument = PDFBackgroundDocument(url: docState.activeDocumentURL, password: previousReader?.password)
        if let previousReader { Task { await previousReader.retire() } }
        PDFImageLayerStore.store(for: doc)?.reset()
        PDFImageLayerStore.store(for: doc)?.updateSourceURL(docState.activeDocumentURL)
        // The edits the stack would undo were just written and the store that held them reset, so
        // its steps can no longer do anything. The page edit itself is undone with Revert.
        docState.primaryPDFView?.window?.undoManager?.removeAllActions()
        SlideThumbnailCache.shared.clear()
        sidebar.outlineNodes = doc.outlineRoot.map { parseOutlineChildren(of: $0, doc: doc) } ?? []
        try? ViewerDocumentStateStore.save(currentViewerState(), for: docState.activeDocumentURL)
        if let page = doc.page(at: target) {
            docState.primaryPDFView?.go(to: page)
        }
        (docState.primaryPDFView as? CustomPDFView)?.overlayView?.repaintWithHotspots()
        loadHotspotsForCurrentPage()
        reloadDocumentAnnotations()
        showToast(message)
    }

    func movePage(from source: Int, to destination: Int) {
        guard source != destination, destination >= 0, destination < docState.totalPages else { return }
        applyPageEdit(
            goTo: destination,
            bookmarks: PDFPageEditing.indices(docState.bookmarkedPages, afterMovingFrom: source, to: destination),
            message: "✓ Moved page \(source + 1) to position \(destination + 1)"
        ) { PDFPageEditing.movePage(from: source, to: destination, in: $0) }
    }

    func deletePage(at index: Int) {
        guard docState.totalPages > 1 else {
            showToast("A document needs at least one page")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete page \(index + 1)?"
        alert.informativeText = "The page is removed from “\(documentDisplayURL.lastPathComponent)”. The file as it is now is kept as an earlier version (Document ▸ Revert to Earlier Version)."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            applyPageEdit(
                goTo: min(index, docState.totalPages - 2),
                bookmarks: PDFPageEditing.indices(docState.bookmarkedPages, afterDeleting: index),
                message: "✓ Deleted page \(index + 1)"
            ) { PDFPageEditing.deletePage(at: index, in: $0) }
        }
        if let window = docState.primaryPDFView?.window {
            alert.beginSheetModal(for: window, completionHandler: apply)
        } else {
            apply(alert.runModal())
        }
    }

    /// Writes one page to a temporary PDF named after the document and page, for dragging out.
    func singlePageFile(for index: Int) -> URL? {
        guard prepareToLeaveDocument() else { return nil }
        guard let page = docState.pdfDocument?.page(at: index), let data = PDFPageEditing.singlePageData(for: page) else { return nil }
        try? FileManager.default.createDirectory(at: shelfFolder, withIntermediateDirectories: true)
        let base = documentDisplayURL.deletingPathExtension().lastPathComponent
        let url = shelfFolder.appendingPathComponent("\(base) p\(index + 1).pdf")
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
    }

    func exportPage(at index: Int) {
        guard prepareToLeaveDocument() else { return }
        guard let page = docState.pdfDocument?.page(at: index), let data = PDFPageEditing.singlePageData(for: page) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(documentDisplayURL.deletingPathExtension().lastPathComponent) p\(index + 1).pdf"
        panel.directoryURL = documentDisplayURL.deletingLastPathComponent()
        let save: (URL) -> Void = { url in
            guard canExportCopy(to: url) else { return }
            do {
                try data.write(to: url, options: .atomic)
                showToast("✓ Saved page \(index + 1) as \(url.lastPathComponent)")
            } catch {
                showToast("⚠️ Not saved: \(error.localizedDescription)")
            }
        }
        if let window = docState.primaryPDFView?.window {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, let url = panel.url { save(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            save(url)
        }
    }

    /// The state stored on the file: bookmarks plus where and how the reader left the document.
    /// Anything at its default is left out, so a file that was only looked at gets nothing written to it.
    func currentViewerState() -> ViewerDocumentState {
        let shownMode = (sidebar.sidebarMode == .results) ? sidebar.previousSidebarMode : sidebar.sidebarMode
        let defaultMode: ViewerSidebarMode = sidebar.outlineNodes.isEmpty ? .thumbnails : .outline
        return ViewerDocumentState(
            bookmarkedPages: docState.bookmarkedPages.sorted(),
            lastPageIndex: docState.currentPageIndex > 0 ? docState.currentPageIndex : nil,
            isContinuousScroll: tools.isContinuousScroll ? true : nil,
            isSidebarVisible: sidebar.prefersSidebar ? nil : false,
            sidebarMode: shownMode == defaultMode ? nil : shownMode.rawValue,
            showsFigureBoxes: tools.isImageHotspotsVisible ? nil : false,
            showsTextBlocks: tools.isTextHotspotsVisible ? true : nil
        )
    }
    
    /// Remembers the reading position and view settings on the file. Called when the window closes,
    /// the app quits or another document replaces this one; not on every page turn, so the file's
    /// metadata is not rewritten (and re-synced) while reading. Fails silently on a read-only file.
    func persistViewerState() {
        guard docState.pdfDocument != nil else { return }
        // Only ordinary documents reuse figure geometry between sessions.
        if docState.pdfDocument?.isEncrypted == false, let background = docState.backgroundDocument {
            Task { await background.saveFigureCache() }
        }
        let state = currentViewerState()
        guard state != ViewerDocumentStateStore.load(for: docState.activeDocumentURL) else { return }
        try? ViewerDocumentStateStore.save(state, for: docState.activeDocumentURL)
    }
    
    /// Lets the window manager save this viewer's edits when the app quits or the window closes.
    func registerViewerSession() {
        let session = PDFDocumentWindowManager.ViewerSession(
            window: { self.docState.primaryPDFView?.window },
            canClose: { !self.hasPendingSaveDecision },
            flush: {
                guard self.prepareToLeaveDocument(closing: true) else { return false }
                self.persistViewerState()
                return true
            },
            saveIfNeeded: {
                self.autoSaveOnDeactivationIfIncremental()
            },
            perform: { command in
                self.performMenuCommand(command)
            },
            makeCloseCleanup: {
                // Only a flushed, permanently closed managed viewer reaches this
                // point. A temporarily hidden tab must keep its document.
                let canvas = self.docState.primaryPDFView
                let document = self.docState.pdfDocument
                return { [weak canvas, weak document] in
                    guard !self.docState.hasUnsavedAnnotations, !self.hasPendingSaveDecision,
                          self.docState.pdfDocument === document else { return false }
                    self.discardDocumentCaches()
                    // AppKit can retain the PDFView after its window and SwiftUI
                    // host have closed. Drop its own strong document reference too.
                    if let canvas, canvas.document === document {
                        if let custom = canvas as? CustomPDFView {
                            custom.detachFromClosedWindow()
                        } else {
                            canvas.document = nil
                        }
                    }
                    self.docState.pdfDocument = nil
                    return true
                }
            }
        )
        PDFDocumentWindowManager.shared.registerSession(session, id: docState.sessionID)
    }

    public func openInApplePreview() {
        flushActiveInlineTextEditing()
        let didSave = (docState.pdfDocument != nil && docState.hasUnsavedAnnotations)
        guard prepareToLeaveDocument() else { return }
        let targetURL = docState.activeDocumentURL
        if let previewURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([targetURL], withApplicationAt: previewURL, configuration: config) { _, error in
                if error != nil {
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(targetURL)
                    }
                }
            }
        } else {
            NSWorkspace.shared.open(targetURL)
        }
        showToast(didSave ? "✓ Saved & opened in macOS Preview" : "Opened in macOS Preview")
    }

    func saveDocument() {
        flushActiveInlineTextEditing()
        if isShowingConvertedCopy {
            // There is no real file to save into yet: ask where the PDF should live.
            saveCopyAs()
        } else {
            performAsyncSave(showFeedback: true)
        }
    }

    /// Synchronizes `PDFImageLayerStore`, live page hotspots, and the background `FigureScans` cache after saving to disk.
    func syncStoresAfterSave(document doc: PDFDocument, savedURL: URL, wasFullRewrite: Bool) {
        let store = PDFImageLayerStore.store(for: doc)
        let editedPages = store?.editedPageIndices ?? []
        store?.didCompleteDiskSave(savedURL: savedURL, wasFullRewrite: wasFullRewrite)
        guard docState.pdfDocument === doc else { return }
        (docState.primaryPDFView as? CustomPDFView)?.cancelPreviewRecovery()
        let stamp = docState.saveLedger.knownStamp
        let background = docState.backgroundDocument
        guard !editedPages.isEmpty || wasFullRewrite else {
            Task { await background?.resetPreviews(to: stamp) }
            return
        }

        // Keep @MainActor hotspot updates instantaneous from live store geometry (never rescan PDFs synchronously here).
        if !editedPages.isEmpty, let store {
            let baseByPage = tools.pageHotspots
            for pageIdx in editedPages {
                guard let page = doc.page(at: pageIdx) else { continue }
                let existingText = (baseByPage[pageIdx] ?? []).filter { $0.kind == .text }
                let currentBaseImages = (baseByPage[pageIdx] ?? []).filter { $0.kind == .image }
                let liveImages = store.liveImageHotspots(on: page, pageIndex: pageIdx, baseHotspots: currentBaseImages)
                tools.pageHotspots[pageIdx] = liveImages + existingText
                tools.scanLedger.imagePages.insert(pageIdx)
            }
        }
        Task(priority: .utility) {
            // Invalidate edited pages on the background copy and re-populate their disk cache off the main thread.
            await background?.didSaveDocument(editedPages: editedPages, updatedImageHotspots: [:], stamp: stamp)
            for pageIdx in editedPages.sorted() {
                if Task.isCancelled { break }
                _ = await background?.imageHotspots(pageIndex: pageIdx)
            }
        }
    }

    /// Refreshes the Notes sidebar only for annotated and currently visible pages (O(edited) for Undo/Redo).
    func reloadAffectedAnnotationPages() {
        guard let doc = docState.pdfDocument else {
            reloadDocumentAnnotations(page: nil)
            return
        }
        var affected = Set(sidebar.notesByPage.keys)
        affected.formUnion(sidebar.pagesWithTextBoxes)
        if let pv = docState.primaryPDFView {
            for p in pv.visiblePages {
                let idx = doc.index(for: p)
                if idx != NSNotFound { affected.insert(idx) }
            }
        }
        if affected.isEmpty {
            return
        }
        let notes = sidebar
        for idx in affected {
            notes.pendingNotePages?.insert(idx)
        }
        guard !notes.notesRefreshScheduled else { return }
        notes.notesRefreshScheduled = true
        DispatchQueue.main.async {
            notes.notesRefreshScheduled = false
            let pages = notes.pendingNotePages
            notes.pendingNotePages = []
            self.refreshNotes(pages: pages)
        }
    }

    /// Refreshes the Notes sidebar for one page, or for every page when `page` is nil (a new document, a
    /// page edit, undo and redo, where the changed page is not known).
    ///
    /// One user action often asks for this several times in a row (the tool's own callback, the change
    /// notification, undo), so the requests are collected and handled together on the next pass of the run loop.
    func reloadDocumentAnnotations(page: Int? = nil) {
        let notes = sidebar
        if let page {
            notes.pendingNotePages?.insert(page)
        } else {
            notes.pendingNotePages = nil
        }
        guard !notes.notesRefreshScheduled else { return }
        notes.notesRefreshScheduled = true
        DispatchQueue.main.async {
            notes.notesRefreshScheduled = false
            let pages = notes.pendingNotePages
            notes.pendingNotePages = []
            self.refreshNotes(pages: pages)
        }
    }

    /// Rebuilds the whole Notes list now, on this thread.
    func reloadDocumentAnnotationsNow() {
        refreshNotes(pages: nil)
    }

    /// Listing notes must never replace imported annotations or infer that
    /// an empty Contents string means an appearance has no visible artwork.
    private func refreshNotes(pages: Set<Int>?) {
        let notes = sidebar
        guard let doc = docState.pdfDocument else {
            notes.notesByPage = [:]
            notes.pagesWithTextBoxes = []
            notes.documentAnnotations = []
            return
        }
        let engine = PDFAnnotationEngine.shared
        let targets: [Int]
        if let pages {
            targets = pages.filter { $0 >= 0 && $0 < doc.pageCount }.sorted()
        } else {
            notes.notesByPage = [:]
            notes.pagesWithTextBoxes = []
            targets = Array(0..<doc.pageCount)
        }
        for index in targets {
            guard let page = doc.page(at: index) else { continue }
            let records = engine.annotationRecords(on: page, pageIndex: index)
            notes.notesByPage[index] = records.isEmpty ? nil : records
            if page.annotations.contains(where: { $0.type == "FreeText" }) {
                notes.pagesWithTextBoxes.insert(index)
            } else {
                notes.pagesWithTextBoxes.remove(index)
            }
        }
        notes.documentAnnotations = notes.notesByPage.keys.sorted().flatMap { notes.notesByPage[$0] ?? [] }
    }

    func exportStudyGuideMarkdownAction() {
        guard let doc = docState.pdfDocument else { return }
        let title = docState.activeDocumentURL.deletingPathExtension().lastPathComponent
        let md = PDFAnnotationEngine.shared.exportStudyGuideMarkdown(from: doc, title: title)
        let pb = NativePDFExtractor.activePasteboard
        pb.clearContents()
        pb.setString(md, forType: .string)
        showToast("✓ Copied Study Guide Markdown to clipboard (Obsidian / Notion)!")
    }
    
    /// Saves the document to a location the user picks.
    ///
    /// For an ordinary PDF this writes a copy and the window keeps working on the original. When the window
    /// shows a converted copy (from a presentation or text document), the saved PDF becomes the document:
    /// later edits and autosaves go to it instead of the temporary copy.
    func saveCopyAs(completion: ((Bool) -> Void)? = nil) {
        flushActiveInlineTextEditing()
        guard let doc = docState.pdfDocument else {
            showToast("⚠️ No open PDF document to save.")
            completion?(false)
            return
        }

        let adoptsSavedFile = isShowingConvertedCopy
        let nameSource = documentDisplayURL
        let parent = nameSource.deletingLastPathComponent()
        let base = nameSource.deletingPathExtension().lastPathComponent
        
        let savePanel = NSSavePanel()
        savePanel.title = adoptsSavedFile ? "Save PDF" : "Save Copy As"
        savePanel.prompt = "Save"
        savePanel.nameFieldStringValue = adoptsSavedFile ? "\(base).pdf" : "\(base) copy.pdf"
        savePanel.directoryURL = parent
        savePanel.allowedContentTypes = [.pdf]
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false
        
        let source = docState.activeDocumentURL
        let handleSaveURL: (URL) -> Void = { targetURL in
            guard docState.pdfDocument === doc, docState.activeDocumentURL == source else {
                completion?(false)
                return
            }
            if !adoptsSavedFile && PDFDocumentSaver.sameFile(source, targetURL) {
                showToast("Choose a different file for the copy.")
                completion?(false)
                return
            }

            let generation = docState.saveLedger.editGeneration
            let expected = docState.saveLedger.effectiveKnownStamp(for: source)
            let recovery = docState.saveLedger.conflictPending ||
                (expected != nil && PDFDocumentSaver.DiskStamp(of: source) != expected)
            let mutationPlan = recovery ? nil : captureDocumentChanges(doc)
            let prepared: PDFDocumentSaver.PreparedWrite
            do {
                prepared = try PDFDocumentSaver.prepareWrite(
                    doc,
                    to: targetURL,
                    onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: targetURL),
                    hasPendingNonFigureEdits: recovery || docState.hasPendingAnnotationEdits,
                    backgroundMutationPlan: mutationPlan
                )
            } catch {
                showToast("⚠️ Not saved: \(error.localizedDescription)")
                completion?(false)
                return
            }

            let viewerState = currentViewerState()
            docState.savingStatusText = "Saving copy…"
            showToast("Saving copy…")

            Task { @MainActor in
                do {
                    let outcome = try await PDFDocumentSaver.completeWriteInBackground(prepared)
                    if docState.savingStatusText == "Saving copy…" {
                        docState.savingStatusText = nil
                    }
                    guard case .written(let writtenStamp) = outcome else {
                        showToast("The copy was superseded by another save.")
                        completion?(false)
                        return
                    }
                    if recovery || adoptsSavedFile {
                        guard docState.pdfDocument === doc, docState.activeDocumentURL == source,
                              docState.saveLedger.editGeneration == generation,
                              (docState.primaryPDFView as? CustomPDFView)?.overlayView?.inlineTextView == nil else {
                            showToast("Copy saved. Newer edits remain open.")
                            completion?(false)
                            return
                        }
                    }
                    // Bookmarks live on the file, so carry them over to the new one.
                    try? ViewerDocumentStateStore.save(viewerState, for: targetURL)
                    if adoptsSavedFile {
                        docState.saveLedger.knownStamp = writtenStamp
                        docState.autoSaveTask?.cancel()
                        docState.autoSaveTask = nil
                        docState.activeDocumentURL = targetURL.standardizedFileURL
                        docState.importSourceURL = nil
                        docState.hasUnsavedAnnotations = false
                        docState.saveErrorMessage = nil
                        docState.convertedCopyHasSessionEdits = false
                        if !isEmbedded, let win = docState.primaryPDFView?.window {
                            win.representedURL = targetURL
                            win.title = targetURL.lastPathComponent
                            PDFDocumentWindowManager.shared.viewerWindow(win, didSwitchTo: targetURL)
                        }
                        showToast("✓ Saved as \(targetURL.lastPathComponent). Edits now go to this file.")
                    } else {
                        showToast("✓ Saved copy to \(targetURL.lastPathComponent)")
                        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                    }
                    completion?(true)
                } catch {
                    if docState.savingStatusText == "Saving copy…" {
                        docState.savingStatusText = nil
                    }
                    showToast("⚠️ Not saved: \(error.localizedDescription)")
                    completion?(false)
                }
            }
        }
        
        if let window = docState.primaryPDFView?.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            savePanel.beginSheetModal(for: window) { response in
                if response == .OK, let targetURL = savePanel.url {
                    handleSaveURL(targetURL)
                } else {
                    completion?(false)
                }
            }
        } else {
            if savePanel.runModal() == .OK, let targetURL = savePanel.url {
                handleSaveURL(targetURL)
            } else {
                completion?(false)
            }
        }
    }
    
    func embedViewerTOCToFile(overwrite: Bool) {
        flushActiveInlineTextEditing()
        let source = docState.activeDocumentURL
        let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
        guard !flatItems.isEmpty else {
            showToast("Table of Contents is empty.")
            return
        }

        guard !hasPendingSaveDecision, let doc = docState.pdfDocument else { return }
        if overwrite {
            guard !doc.isEncrypted && doc.allowsCopying && doc.allowsPrinting else {
                showToast("This PDF is protected. Save a copy with the table of contents instead.")
                return
            }
            // Text and figure edits share the same save generation as the outline.
            // A second disk-only rewrite could lose them or mark newer edits clean.
            _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: flatItems, prepareForFileWrite: false)
            scheduleAutoSave(outlineOnly: true)
            performAsyncSave(showFeedback: true)
            return
        }

        let performEmbed: (URL) -> Void = { targetURL in
            guard docState.pdfDocument === doc, docState.activeDocumentURL == source,
                  canExportCopy(to: targetURL), prepareToLeaveDocument() else { return }
            if let expected = docState.saveLedger.effectiveKnownStamp(for: source),
               PDFDocumentSaver.DiskStamp(of: source) != expected {
                showToast("The PDF changed on disk. Reload it before saving a copy with the table of contents.")
                return
            }
            Task { @MainActor in
                do {
                    _ = try await PDFOutlineEngine.shared.embedTOC(sourceURL: source, outputURL: targetURL, items: flatItems)
                    guard docState.pdfDocument === doc, docState.activeDocumentURL == source else { return }
                    showToast("Saved a copy with the table of contents.")
                    NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                } catch {
                    guard docState.pdfDocument === doc, docState.activeDocumentURL == source else { return }
                    showToast("Could not save the table of contents. \(error.localizedDescription)")
                }
            }
        }

        let parent = documentDisplayURL.deletingLastPathComponent()
        let base = documentDisplayURL.deletingPathExtension().lastPathComponent
        let savePanel = NSSavePanel()
        savePanel.title = "Save Copy with Table of Contents"
        savePanel.prompt = "Save"
        savePanel.nameFieldStringValue = "\(base) (with TOC).pdf"
        savePanel.directoryURL = parent
        savePanel.allowedContentTypes = [.pdf]
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false

        if let window = docState.primaryPDFView?.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            savePanel.beginSheetModal(for: window) { response in
                if response == .OK, let targetURL = savePanel.url {
                    performEmbed(targetURL)
                }
            }
        } else if savePanel.runModal() == .OK, let targetURL = savePanel.url {
            performEmbed(targetURL)
        }
    }

    func exportViewerTOCMarkdown() {
        let flatItems = flattenOutlineNodes(sidebar.outlineNodes)
        let md = PDFOutlineEngine.shared.generateMarkdown(for: flatItems, title: documentDisplayURL.deletingPathExtension().lastPathComponent)
        NativePDFExtractor.activePasteboard.clearContents()
        NativePDFExtractor.activePasteboard.setString(md, forType: .string)
        showToast("✓ Copied Table of Contents Markdown to clipboard!")
    }
    
    func convertTOCItemsToNodes(_ items: [PDFTOCItem]) -> [TOCItemNode] {
        guard !items.isEmpty else { return [] }
        
        final class TempNode {
            let id: UUID = UUID()
            var title: String
            var pageIndex: Int?
            var level: Int
            var children: [TempNode] = []
            
            init(title: String, pageIndex: Int?, level: Int) {
                self.title = title
                self.pageIndex = pageIndex
                self.level = level
            }
            
            func toTOCItemNode() -> TOCItemNode {
                TOCItemNode(
                    id: id,
                    title: title,
                    pageIndex: pageIndex,
                    level: level,
                    destinationPoint: nil,
                    children: children.map { $0.toTOCItemNode() }
                )
            }
        }
        
        var roots: [TempNode] = []
        var stack: [TempNode] = []
        
        for item in items {
            let pIdx = max(0, item.pageNumber - 1)
            let node = TempNode(title: item.title, pageIndex: pIdx, level: item.level)
            
            while let top = stack.last, top.level >= item.level {
                stack.removeLast()
            }
            
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            
            stack.append(node)
        }
        
        return roots.map { $0.toTOCItemNode() }
    }

    func flattenOutlineNodes(_ nodes: [TOCItemNode], currentLevel: Int = 0) -> [PDFTOCItem] {
        var items: [PDFTOCItem] = []
        for n in nodes {
            items.append(PDFTOCItem(title: n.title, pageNumber: (n.pageIndex ?? 0) + 1, level: currentLevel))
            if !n.children.isEmpty {
                items.append(contentsOf: flattenOutlineNodes(n.children, currentLevel: currentLevel + 1))
            }
        }
        return items
    }
    
    func goToPage(_ index: Int) {
        guard let doc = docState.pdfDocument, index >= 0, index < doc.pageCount else { return }
        self.docState.currentPageIndex = index
        self.docState.pageInputText = "\(index + 1)"
        if let targetPage = doc.page(at: index) {
            docState.primaryPDFView?.go(to: targetPage)
            if tools.isSmartFitActive {
                (docState.primaryPDFView as? CustomPDFView)?.applySmartScale(for: targetPage, animated: false)
            }
        }
    }

    /// Forces macOS window toolbar items (especially the dynamic page-count pager) to re-measure their
    /// fitting width after `totalPages` changes so Liquid Glass slots never clip or overlap neighbors.
    func refreshWindowToolbarLayout() {
        guard !isEmbedded else { return }
        DispatchQueue.main.async {
            guard let window = self.docState.primaryPDFView?.window,
                  let toolbar = window.toolbar else { return }
            for item in toolbar.items {
                item.view?.invalidateIntrinsicContentSize()
                item.view?.needsLayout = true
                item.view?.superview?.needsLayout = true
            }
            toolbar.validateVisibleItems()
            window.contentView?.superview?.needsLayout = true
            window.contentView?.superview?.layoutSubtreeIfNeeded()
        }
    }
}
