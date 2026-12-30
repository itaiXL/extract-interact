//
//  NativePDFDocumentViewer+Tools.swift
//  ExtractInteract
//
//  Window helpers and the markup and inspection tool actions of the viewer.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

extension NativePDFDocumentViewer {
    // MARK: - MacBook Preview Helper Methods
    func toggleSidebar(for mode: ViewerSidebarMode) {
        withAnimation(.easeInOut(duration: 0.18)) {
            sidebar.isSidebarVisible = true
            sidebar.sidebarMode = mode
        }
    }

    func toggleFullScreen() {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            window.toggleFullScreen(nil)
        }
    }

    func rotateCurrentPage(clockwise: Bool) {
        guard let doc = docState.pdfDocument,
              let page = doc.page(at: docState.currentPageIndex) else { return }
        let delta = clockwise ? 90 : 270
        let pageIndex = docState.currentPageIndex
        let before = page.rotation
        let after = (before + delta) % 360
        setRotation(after, of: page, at: pageIndex, in: doc, undoingTo: before)
        showToast("Rotated page \(pageIndex + 1) \(clockwise ? "90° clockwise" : "90° counter-clockwise")")
    }

    /// Applies a page rotation and registers its inverse, so ⌘Z turns the page back.
    private func setRotation(_ rotation: Int, of page: PDFPage, at pageIndex: Int, in doc: PDFDocument, undoingTo previous: Int) {
        page.rotation = rotation
        scheduleAutoSave(rotationPage: pageIndex)
        let docKey = SlideThumbnailCache.key(for: doc)
        SlideThumbnailCache.shared.invalidate(docKey: docKey, pageIndex: pageIndex)
        docState.primaryPDFView?.layoutDocumentView()
        if let view = docState.primaryPDFView as? CustomPDFView {
            if tools.isSmartFitActive, docState.currentPageIndex == pageIndex, view.document === doc {
                view.applySmartScale(for: page)
            }
            view.overlayView?.repaintWithHotspots()
        }
        guard let undoManager = docState.primaryPDFView?.window?.undoManager else { return }
        // The page is the target, so the step goes away with it rather than pointing at nothing.
        undoManager.registerUndo(withTarget: page) { [page] _ in
            setRotation(previous, of: page, at: pageIndex, in: doc, undoingTo: rotation)
        }
        undoManager.setActionName("Rotate Page")
    }
    
    func showToast(_ rawMessage: String) {
        let message = Self.calmToastText(rawMessage)
        withAnimation(.easeInOut(duration: 0.2)) {
            feedback.toastMessage = message
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run {
                if self.feedback.toastMessage == message {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        self.feedback.toastMessage = nil
                    }
                }
            }
        }
    }
    
    /// Toast text without picture emoji. The plain marks that carry meaning (✓, ⚠, ★) are kept.
    static func calmToastText(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { scalar in
            if scalar.value == 0xFE0F || scalar.value == 0x200D { return false }
            return !(scalar.properties.isEmoji && scalar.value >= 0x1F000)
        }
        var result = String(String.UnicodeScalarView(scalars))
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
    
    func openNewPDFTab() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Open in Tab"
        if panel.runModal() == .OK {
            let currentWin = self.docState.primaryPDFView?.window ?? NSApp.keyWindow
            for url in panel.urls {
                PDFDocumentWindowManager.shared.openViewer(for: url, asTabIn: currentWin)
            }
        }
    }

    func mergeAllWindowsAction() {
        let targetWin = self.docState.primaryPDFView?.window ?? NSApp.keyWindow
        if let window = targetWin {
            window.mergeAllWindows(nil)
            window.tabGroup?.selectedWindow = window
            showToast("✓ Merged all PDF windows into tabs")
        }
    }

    func moveCurrentTabToNewWindowAction() {
        if let window = self.docState.primaryPDFView?.window ?? NSApp.keyWindow {
            window.moveTabToNewWindow(nil)
            showToast("Moved tab to new window")
        }
    }

    func toggleTabBarAction() {
        if let window = self.docState.primaryPDFView?.window ?? NSApp.keyWindow {
            window.toggleTabBar(nil)
        }
    }

    // MARK: - Academic & Markup Action Handlers
    /// The undo manager a document-level `⌘Z` should act on, or `nil` when it must not act.
    ///
    /// Two cases are refused rather than handled. An inline editor still holding the keyboard owns
    /// its own undo stack, so the document's is left alone until that session commits. And a
    /// session's own undo group may still be open, which would make `undo()` pop a group that is
    /// not finished being built.
    ///
    /// The open group is asked about directly rather than inferred from `groupingLevel`: with
    /// `groupsByEvent` on, the level is routinely 1 for the automatic per-event group, which
    /// `undo()` closes by itself and which must not block anything.
    func documentUndoManagerForUndoCommand(in window: NSWindow?) -> UndoManager? {
        let overlay = (docState.primaryPDFView as? CustomPDFView)?.overlayView
        if overlay?.inlineTextView != nil { return nil }
        if overlay?.hasOpenTextEditingUndoGroup == true { return nil }
        return (window ?? docState.primaryPDFView?.window)?.undoManager
    }

    func isUserTypingInTextInput(window: NSWindow?) -> Bool {
        if isSearchFieldFocused || isPageInputFocused || tools.isInlineTextEditing {
            return true
        }
        if (docState.primaryPDFView as? CustomPDFView)?.overlayView?.inlineTextView != nil {
            return true
        }
        if let responder = window?.firstResponder {
            if responder is NSTextView || responder is NSText {
                return true
            }
        }
        return false
    }

    func triggerHighlightOrToggleHighlighter() {
        tools.activeMarkupStyle = .highlight
        if let sel = docState.primaryPDFView?.currentSelection,
           let str = sel.string,
           !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let doc = docState.pdfDocument {
            let targetPage = sel.pages.first ?? docState.primaryPDFView?.currentPage ?? doc.page(at: docState.currentPageIndex)
            if let page = targetPage {
                let pageIdx = doc.index(for: page)
                if let _ = PDFAnnotationEngine.shared.addHighlight(
                    to: page,
                    pageIndex: pageIdx,
                    selection: sel,
                    color: tools.activeHighlightColor,
                    style: .highlight,
                    undoManager: docState.primaryPDFView?.window?.undoManager
                ) {
                    docState.primaryPDFView?.clearSelection()
                    scheduleAutoSave(annotationPage: pageIdx)
                    reloadDocumentAnnotations(page: pageIdx)
                    (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                    showToast("✓ Highlighted selected text (\(tools.activeHighlightColor.rawValue))")
                    return
                }
            }
        }
        
        tools.isHighlighterActive.toggle()
        if tools.isHighlighterActive {
            tools.isAddNoteModeActive = false
            tools.isAddTextBoxModeActive = false
            tools.isSnipModeActive = false
            tools.isLoupeActive = false
            showToast("✏️ Highlighter Active: Drag across text")
        } else {
            showToast("Highlighter Off")
        }
    }

    func triggerUnderlineOrToggleUnderliner() {
        tools.activeMarkupStyle = .underline
        if let sel = docState.primaryPDFView?.currentSelection,
           let str = sel.string,
           !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let doc = docState.pdfDocument {
            let targetPage = sel.pages.first ?? docState.primaryPDFView?.currentPage ?? doc.page(at: docState.currentPageIndex)
            if let page = targetPage {
                let pageIdx = doc.index(for: page)
                if let _ = PDFAnnotationEngine.shared.addHighlight(
                    to: page,
                    pageIndex: pageIdx,
                    selection: sel,
                    color: tools.activeHighlightColor,
                    style: .underline,
                    undoManager: docState.primaryPDFView?.window?.undoManager
                ) {
                    docState.primaryPDFView?.clearSelection()
                    scheduleAutoSave(annotationPage: pageIdx)
                    reloadDocumentAnnotations(page: pageIdx)
                    (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                    showToast("✓ Underlined selected text (\(tools.activeHighlightColor.rawValue))")
                    return
                }
            }
        }
        
        tools.isHighlighterActive.toggle()
        if tools.isHighlighterActive {
            tools.isAddNoteModeActive = false
            tools.isAddTextBoxModeActive = false
            tools.isSnipModeActive = false
            tools.isLoupeActive = false
            showToast("✏️ Underline Tool Active: Drag across text")
        } else {
            showToast("Underline Tool Off")
        }
    }

    func toggleStickyNoteMode() {
        tools.isAddNoteModeActive.toggle()
        if tools.isAddNoteModeActive {
            tools.isHighlighterActive = false
            tools.isAddTextBoxModeActive = false
            tools.isSnipModeActive = false
            tools.isLoupeActive = false
            showToast("📝 Sticky Note Active: Click on slide to place note")
        } else {
            showToast("Sticky Note Mode Off")
        }
    }

    var bookmarkActionLabel: String {
        docState.bookmarkedPages.contains(docState.currentPageIndex) ? "Remove bookmark" : "Bookmark this page"
    }

    func toggleBookmarkForCurrentPage() {
        let wasBookmarked = docState.bookmarkedPages.contains(docState.currentPageIndex)
        if wasBookmarked {
            docState.bookmarkedPages.remove(docState.currentPageIndex)
        } else {
            docState.bookmarkedPages.insert(docState.currentPageIndex)
        }

        // Bookmarks are stored on the file itself, so they are there the next time it is opened.
        do {
            try ViewerDocumentStateStore.save(currentViewerState(), for: docState.activeDocumentURL)
            showToast(wasBookmarked
                ? "Bookmark removed from Slide \(docState.currentPageIndex + 1)"
                : "★ Bookmarked Slide \(docState.currentPageIndex + 1)")
        } catch {
            showToast("⚠️ Bookmark kept for this session only: the file can’t be changed")
        }
    }

    func toggleTextHotspots() {
        self.tools.isTextHotspotsVisible.toggle()
        if self.tools.isTextHotspotsVisible {
            self.ensureTextHotspotsLoaded()
        }
        (self.docState.primaryPDFView as? CustomPDFView)?.isTextHotspotsVisible = self.tools.isTextHotspotsVisible
        (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
        self.showToast(self.tools.isTextHotspotsVisible ? "📝 Text Blocks On" : "Text Blocks Off")
    }

    func toggleTextBoxClickToPlaceMode() {
        // Edit Mode is deliberately not cleared here: Add Text is reached from inside Edit Mode's
        // own banner, and switching the room off to arm a tool in it closed the editor it opened.
        tools.isHighlighterActive = false
        tools.isAddNoteModeActive = false
        tools.isSnipModeActive = false
        tools.isLoupeActive = false
        tools.isMultiSelectModeActive = false
        tools.isAddTextBoxModeActive.toggle()
        if tools.isAddTextBoxModeActive {
            showToast("🔤 Text Tool: Click anywhere on the slide to place text")
        } else {
            showToast("Text Tool Off")
        }
    }

    func toggleTextBoxMode() {
        // See `toggleTextBoxClickToPlaceMode`: Edit Mode is the room, not one of the tools.
        tools.isHighlighterActive = false
        tools.isAddNoteModeActive = false
        tools.isSnipModeActive = false
        tools.isLoupeActive = false
        tools.isMultiSelectModeActive = false

        guard let customView = docState.primaryPDFView as? CustomPDFView else {
            tools.isAddTextBoxModeActive.toggle()
            return
        }

        // If the pointer is currently hovering over the slide viewport, place immediately under the cursor;
        // otherwise cascade near the slide center so multiple presses never stack on top of each other.
        if let window = customView.window,
           let doc = docState.pdfDocument {
            #if DEBUG
            let winPt = DebugAutomationHarness.effectiveMouseLocation(in: window)
            #else
            let winPt = window.mouseLocationOutsideOfEventStream
            #endif
            let viewPt = customView.convert(winPt, from: nil)
            if customView.bounds.contains(viewPt),
               let page = customView.page(for: viewPt, nearest: false),
               let overlay = customView.overlayView {
                let pagePt = customView.convert(viewPt, to: page)
                let pageIndex = doc.index(for: page)
                let box = PDFAnnotationEngine.shared.addFreeTextBox(
                    to: page,
                    pageIndex: pageIndex,
                    at: pagePt,
                    color: tools.activeHighlightColor,
                    text: "",
                    allowEmpty: true,
                    fontSize: tools.activeFontSize,
                    fontColor: NSColor(tools.activeTextColor),
                    isBold: tools.activeIsBold,
                    isItalic: tools.activeIsItalic,
                    alignment: tools.activeAlignment,
                    undoManager: window.undoManager
                )
                tools.isAddTextBoxModeActive = false
                overlay.startInlineEditing(for: box, on: page)
                customView.forceRedrawAnnotations()
                showToast("🔤 Text Box placed at cursor — type your note")
                return
            }
        }

        customView.insertTextBoxAtCenter()
        showToast("🔤 Text Box inserted — type your note")
    }

    func toggleImageEditMode() {
        tools.isImageEditModeActive.toggle()
        if tools.isImageEditModeActive {
            tools.isHighlighterActive = false
            tools.isAddNoteModeActive = false
            tools.isAddTextBoxModeActive = false
            tools.isSnipModeActive = false
            tools.isMultiSelectModeActive = false
            tools.isLoupeActive = false
            // Figures still show their boxes, since a figure has to be found before it can be
            // grabbed. Text does not: it is edited in place, so the I-beam and the caret are the
            // affordance rather than a box around every line.
            tools.isImageHotspotsVisible = true
            tools.isTextHotspotsVisible = false
            showToast("✏️ Edit Mode: click any text to edit it, or any figure to move or resize")
        } else {
            showToast("Edit Figures Off")
        }
    }

    func toggleMultiSelectMode() {
        tools.isMultiSelectModeActive.toggle()
        if tools.isMultiSelectModeActive {
            tools.isHighlighterActive = false
            tools.isAddNoteModeActive = false
            tools.isAddTextBoxModeActive = false
            tools.isSnipModeActive = false
            tools.isImageEditModeActive = false
            tools.isLoupeActive = false
            tools.isImageHotspotsVisible = true
            showToast("📸 Multi-Select Active: Click figures or drag marquee to collect & stitch")
        } else {
            showToast("Multi-Select Mode Off")
        }
    }

    @discardableResult
    func pasteClipboardImageOntoCurrentSlide() -> Bool {
        guard let customView = docState.primaryPDFView as? CustomPDFView else {
            return false
        }
        return customView.pasteImageFromPasteboard()
    }

    @discardableResult
    func duplicateSelectedItemOrBookmark() -> Bool {
        if let customView = docState.primaryPDFView as? CustomPDFView,
           customView.duplicateSelectedItem() {
            return true
        }
        toggleBookmarkForCurrentPage()
        return true
    }

    @discardableResult
    func cutSelectedItem() -> Bool {
        guard let customView = docState.primaryPDFView as? CustomPDFView else { return false }
        return customView.overlayView?.cutCurrentSelection() ?? false
    }

    func placeShelfItemOnCurrentSlide(_ item: FigureShelfItem) {
        guard let customView = docState.primaryPDFView as? CustomPDFView else { return }
        let preferredSize: CGSize?
        if let hotspot = item.hotspot,
           let srcPage = docState.pdfDocument?.page(at: item.pageIndex) {
            preferredSize = hotspot.pdfRect(in: srcPage.bounds(for: .mediaBox), rotation: srcPage.rotation).size
        } else {
            preferredSize = nil
        }
        let decodedCG = NativePDFExtractor.decodeFullResolutionImage(at: item.fileURL)?.cgImage
            ?? item.image.resolvedCGImage()
        customView.insertImage(
            item.image,
            cgImage: decodedCG,
            preferredPointSize: preferredSize
        )
    }

    func toggleSnipMode() {
        tools.isSnipModeActive.toggle()
        if tools.isSnipModeActive {
            tools.isAddTextBoxModeActive = false
            tools.isAddNoteModeActive = false
            tools.isHighlighterActive = false
            tools.isImageEditModeActive = false
            tools.isMultiSelectModeActive = false
            tools.isLoupeActive = false
            showToast("Drag to copy an area or click a figure. Right-click to upscale.")
        } else {
            (docState.primaryPDFView as? CustomPDFView)?.snipStartPoint = nil
            (docState.primaryPDFView as? CustomPDFView)?.currentSnipRect = nil
            (docState.primaryPDFView as? CustomPDFView)?.overlayView?.repaintWithHotspots()
            showToast("HD Snip Mode Off")
        }
    }

    func toggleMarkupToolbar() {
        withAnimation(.easeInOut(duration: 0.16)) {
            tools.isMarkupBarVisible.toggle()
        }
    }

    @discardableResult
    func handleDeleteKey() -> Bool {
        let ov = (docState.primaryPDFView as? CustomPDFView)?.overlayView
        if ov?.inlineTextView != nil { return false }
        if tools.selectedTextAnnotationRecord != nil || ov?.selectedTextAnnotation != nil {
            let page = tools.selectedTextAnnotationRecord?.pageIndex ?? docState.currentPageIndex
            (docState.primaryPDFView as? CustomPDFView)?.deleteSelectedAnnotation()
            tools.selectedTextAnnotationRecord = nil
            reloadDocumentAnnotations(page: page)
            scheduleAutoSave(annotationPage: page)
            return true
        }
        if ov?.selectedTextLayerItemID != nil || ov?.selectedImageItemID != nil {
            (docState.primaryPDFView as? CustomPDFView)?.deleteSelectedAnnotation()
            return true
        }
        return false
    }

    @discardableResult
    func handleEscapeKey() -> Bool {
        if let ov = (docState.primaryPDFView as? CustomPDFView)?.overlayView, ov.inlineTextView != nil {
            ov.endInlineEditing(commit: false)
            return true
        }
        if let ov = (docState.primaryPDFView as? CustomPDFView)?.overlayView,
           tools.selectedTextAnnotationRecord != nil || ov.selectedTextAnnotation != nil || ov.selectedTextLayerItemID != nil || ov.selectedImageItemID != nil {
            ov.selectedTextAnnotation = nil
            ov.selectedTextAnnotationPage = nil
            ov.clearTextLayerSelection()
            ov.clearImageSelection()
            ov.cancelPendingImageDragOrResize()
            tools.selectedTextAnnotationRecord = nil
            ov.repaintWithHotspots()
            return true
        }
        if tools.isImageEditModeActive {
            tools.isImageEditModeActive = false
            return true
        }
        if tools.isMultiSelectModeActive {
            tools.isMultiSelectModeActive = false
            return true
        }
        if tools.isSnipModeActive {
            tools.isSnipModeActive = false
            (docState.primaryPDFView as? CustomPDFView)?.snipStartPoint = nil
            (docState.primaryPDFView as? CustomPDFView)?.currentSnipRect = nil
            (docState.primaryPDFView as? CustomPDFView)?.overlayView?.repaintWithHotspots()
            return true
        }
        if tools.isHighlighterActive {
            tools.isHighlighterActive = false
            return true
        }
        if tools.isAddNoteModeActive {
            tools.isAddNoteModeActive = false
            return true
        }
        if tools.isAddTextBoxModeActive {
            tools.isAddTextBoxModeActive = false
            return true
        }
        if tools.isLoupeActive {
            tools.isLoupeActive = false
            return true
        }
        if search.isSearchVisible {
            closeSearch()
            return true
        }
        if tools.activePopoverRecord != nil {
            tools.activePopoverRecord = nil
            return true
        }
        return false
    }

    // MARK: - Figure Shelf and Quick Look

    /// Folder for this viewer's shelf and Quick Look PNGs. Removed when the shelf is cleared.
    var shelfFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractShelf-\(docState.sessionID.uuidString)", isDirectory: true)
    }

    /// Writes a figure to a unique PNG named after the document and page, for dragging, Quick Look and saving.
    func writeFigureFile(_ image: NSImage, pageIndex: Int, suffix: String) -> URL? {
        guard let data = image.pngData() else { return nil }
        try? FileManager.default.createDirectory(at: shelfFolder, withIntermediateDirectories: true)
        let base = documentDisplayURL.deletingPathExtension().lastPathComponent
        let token = UUID().uuidString.prefix(6)
        let url = shelfFolder.appendingPathComponent("\(base) p\(pageIndex + 1) \(suffix)-\(token).png")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func performFigureCommand(_ command: CustomPDFView.FigureCommand, hotspot: Hotspot, page: PDFPage) {
        guard let image = NativePDFExtractor.shared.extractImage(for: hotspot, on: page) else {
            showToast("⚠️ That figure could not be extracted")
            return
        }
        switch command {
        case .addToShelf:
            guard !feedback.shelfItems.contains(where: { $0.id == hotspot.id }) else {
                showToast("Already on the shelf")
                return
            }
            guard let url = writeFigureFile(image, pageIndex: hotspot.pageIndex, suffix: "figure \(feedback.shelfItems.count + 1)") else {
                showToast("⚠️ The figure could not be added to the shelf")
                return
            }
            withAnimation(.easeInOut(duration: 0.18)) {
                feedback.shelfItems.append(FigureShelfItem(id: hotspot.id, image: image, pageIndex: hotspot.pageIndex, fileURL: url, hotspot: hotspot))
            }
            (docState.primaryPDFView as? CustomPDFView)?.syncMultiSelection(with: feedback.shelfItems.compactMap(\.hotspot))
            showToast("Added to shelf (\(feedback.shelfItems.count))")
        case .quickLook:
            if let url = writeFigureFile(image, pageIndex: hotspot.pageIndex, suffix: "preview") {
                feedback.quickLookURL = url
            }
        }
    }

    func syncShelfWithMultiSelectedHotspots(_ hotspots: [Hotspot]) {
        guard let doc = docState.pdfDocument else { return }
        var updated: [FigureShelfItem] = []
        let existingById = Dictionary(uniqueKeysWithValues: feedback.shelfItems.map { ($0.id, $0) })

        for (idx, h) in hotspots.enumerated() {
            if let existing = existingById[h.id] {
                updated.append(existing)
            } else if let page = doc.page(at: h.pageIndex),
                      let image = NativePDFExtractor.shared.extractImage(for: h, on: page),
                      let url = writeFigureFile(image, pageIndex: h.pageIndex, suffix: "figure \(idx + 1)") {
                updated.append(FigureShelfItem(id: h.id, image: image, pageIndex: h.pageIndex, fileURL: url, hotspot: h))
            }
        }

        // Clean up temp PNGs for deselected items
        let keptIDs = Set(updated.map(\.id))
        for old in feedback.shelfItems where !keptIDs.contains(old.id) {
            try? FileManager.default.removeItem(at: old.fileURL)
        }

        withAnimation(.easeInOut(duration: 0.16)) {
            feedback.shelfItems = updated
        }
    }

    func copyShelfItem(_ item: FigureShelfItem) {
        NativePDFExtractor.shared.writeImageToPasteboard(item.image, name: item.fileURL.deletingPathExtension().lastPathComponent)
        showToast("✓ Figure from page \(item.pageIndex + 1) copied")
    }

    func removeShelfItem(_ item: FigureShelfItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        withAnimation(.easeInOut(duration: 0.18)) {
            feedback.shelfItems.removeAll { $0.id == item.id }
        }
        (docState.primaryPDFView as? CustomPDFView)?.syncMultiSelection(with: feedback.shelfItems.compactMap(\.hotspot))
    }

    func clearShelf() {
        try? FileManager.default.removeItem(at: shelfFolder)
        withAnimation(.easeInOut(duration: 0.18)) {
            feedback.shelfItems.removeAll()
        }
        (docState.primaryPDFView as? CustomPDFView)?.clearMultiSelection()
    }

    private func copyShelfStitched(layout: Int, label: String) {
        let images = feedback.shelfItems.map(\.image)
        guard images.count >= 2 else { return }
        let count = images.count
        DispatchQueue.global(qos: .userInitiated).async {
            let stitched: NSImage?
            switch layout {
            case 1: stitched = NativePDFExtractor.shared.stitchImagesVertically(images)
            case 2: stitched = NativePDFExtractor.shared.stitchImagesGrid(images)
            default: stitched = NativePDFExtractor.shared.stitchImagesHorizontally(images)
            }
            guard let result = stitched else { return }
            DispatchQueue.main.async {
                NativePDFExtractor.shared.writeImageToPasteboard(result, name: "shelf_\(count)_figures")
                self.showToast("✓ \(count) figures copied \(label)")
            }
        }
    }

    func copyShelfSideBySide() {
        copyShelfStitched(layout: 0, label: "side by side")
    }

    func copyShelfVertical() {
        copyShelfStitched(layout: 1, label: "stacked vertically")
    }

    func copyShelfGrid() {
        copyShelfStitched(layout: 2, label: "in 2× grid")
    }

    func saveShelfToFolder() {
        guard !feedback.shelfItems.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.message = "Choose a folder for the \(feedback.shelfItems.count) figure(s) on the shelf"
        panel.directoryURL = documentDisplayURL.deletingLastPathComponent()
        let items = feedback.shelfItems
        let save: (URL) -> Void = { folder in
            var saved: [URL] = []
            for item in items {
                var target = folder.appendingPathComponent(item.fileURL.lastPathComponent)
                var attempt = 2
                while FileManager.default.fileExists(atPath: target.path) {
                    let base = item.fileURL.deletingPathExtension().lastPathComponent
                    target = folder.appendingPathComponent("\(base) (\(attempt)).png")
                    attempt += 1
                }
                if (try? FileManager.default.copyItem(at: item.fileURL, to: target)) != nil {
                    saved.append(target)
                }
            }
            if saved.count == items.count {
                showToast("✓ Saved \(saved.count) figure(s)")
            } else {
                showToast("⚠️ Saved \(saved.count) of \(items.count) figures")
            }
            if !saved.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(saved)
            }
        }
        if let window = docState.primaryPDFView?.window {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, let folder = panel.url { save(folder) }
            }
        } else if panel.runModal() == .OK, let folder = panel.url {
            save(folder)
        }
    }

    // MARK: - Edit Mode & Hover Figure Bitmap Pre-Warming

    /// Pre-extracts and decodes baseline figure `CGImage`s off the main thread for visible pages
    /// (and immediately on figure hover) so `mouseDown` finds warm bitmaps in `0 ms`.
    func prewarmFigureBitmaps(forPages pageIndices: [Int], priorityHotspot: Hotspot? = nil) {
        guard let doc = docState.pdfDocument, !doc.isEncrypted,
              let background = docState.backgroundDocument else { return }

        let store = PDFImageLayerStore.store(for: doc)
        var orderedPages = pageIndices
        if let priority = priorityHotspot {
            orderedPages.removeAll { $0 == priority.pageIndex }
            orderedPages.insert(priority.pageIndex, at: 0)
        }

        var workByPage: [(pageIndex: Int, requests: [(hotspot: Hotspot, forceRetinaCrop: Bool)])] = []
        for pIdx in orderedPages {
            guard pIdx >= 0, pIdx < doc.pageCount,
                  let page = doc.page(at: pIdx),
                  NativePDFPage.liveRevision(for: page) == 0 else { continue }

            var pageImages = (tools.pageHotspots[pIdx] ?? []).filter { $0.kind == .image }
            if let priority = priorityHotspot, priority.pageIndex == pIdx {
                if !pageImages.contains(where: { $0.id == priority.id }) {
                    pageImages.insert(priority, at: 0)
                } else {
                    pageImages.removeAll { $0.id == priority.id }
                    pageImages.insert(priority, at: 0)
                }
            }
            guard !pageImages.isEmpty else { continue }

            var reqs: [(hotspot: Hotspot, forceRetinaCrop: Bool)] = []
            for spot in pageImages {
                // Edited/tracked items already retain their decoded cgImage in PDFImageLayerStore.
                if store?.existingItem(for: spot, on: pIdx)?.cgImage != nil { continue }
                let crop = spot.isVectorGraphic
                if !NativePDFExtractor.shared.hasCachedImage(for: spot, on: page, forceRetinaCrop: crop) {
                    reqs.append((hotspot: spot, forceRetinaCrop: crop))
                }
            }
            if !reqs.isEmpty {
                workByPage.append((pageIndex: pIdx, requests: reqs))
            }
        }

        guard !workByPage.isEmpty else { return }
        tools.figureImagePrewarmTask?.cancel()
        let taskPriority: TaskPriority = (priorityHotspot != nil) ? .userInitiated : .utility
        tools.figureImagePrewarmTask = Task(priority: taskPriority) { [weak doc] in
            for entry in workByPage {
                if Task.isCancelled { return }
                let results = await background.extractFigureImages(requests: entry.requests, pageIndex: entry.pageIndex)
                if Task.isCancelled || results.isEmpty { continue }
                await MainActor.run {
                    guard !Task.isCancelled, let doc, self.docState.pdfDocument === doc,
                          let mainPage = doc.page(at: entry.pageIndex),
                          NativePDFPage.liveRevision(for: mainPage) == 0 else { return }
                    let hotspotByID = Dictionary(uniqueKeysWithValues: entry.requests.map { ($0.hotspot.id, $0.hotspot) })
                    for res in results {
                        guard let spot = hotspotByID[res.hotspotID] else { continue }
                        let img = NSImage(cgImage: res.cgImage, size: res.pointSize)
                        NativePDFExtractor.shared.seedCachedImage(
                            img,
                            for: spot,
                            on: mainPage,
                            forceRetinaCrop: res.forceRetinaCrop
                        )
                    }
                }
            }
        }
    }
}
