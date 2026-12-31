//
//  NativePDFDocumentViewer.swift
//  ExtractInteract
//
//  Standalone native macOS PDF inspection and extraction window.
//  Provides a lightweight, full-bleed document viewer matching Apple Preview.app
//  enhanced with 3× Retina supersampling, interactive figure & text hotspots,
//  microscopic 2.5× loupe, drag-and-drop, and Apple Silicon Vision OCR.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import QuickLook
import os

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "NativeDocumentViewer")

// MARK: - Standalone Document Viewer View
public struct NativePDFDocumentViewer: View {
    public let fileURL: URL
    public let isEmbedded: Bool
    public var onPDFDropped: ((URL) -> Void)?
    @Binding public var requestedPageIndex: Int?

    // The viewer's state lives in observable models (see `ViewerModels.swift`). Each part of the window
    // reads only the values it shows, so a change to one value redraws only the parts that use it.

    /// The open file, the page being read, and saving.
    @State var docState: ViewerDocumentModel
    /// The sidebar: which list it shows, the Table of Contents being edited, and the Notes list.
    @State var sidebar = ViewerSidebarModel()
    /// Tools, markup and text formatting, and the figure and text boxes found on each page.
    @State var tools = ViewerToolsModel()
    /// The search bar, its query and the matches.
    @State var search = ViewerSearchModel()
    /// Toasts, export progress, the figure shelf and Quick Look.
    @State var feedback = ViewerFeedbackModel()

    // Keyboard focus can only be held by a view, so these stay here.
    @FocusState var isPageInputFocused: Bool
    @FocusState var isSearchFieldFocused: Bool
    @State private var pageJumpDraft = ""
    @State private var showsPageJump = false
    @FocusState private var pageJumpFocused: Bool

    /// Colours offered for text boxes in the markup bar.
    let standardTextColors: [Color] = [
        .black,
        Color(nsColor: .darkGray),
        Color(nsColor: .systemRed),
        Color(nsColor: .systemBlue),
        Color(nsColor: .systemGreen),
        Color(nsColor: .systemOrange),
        Color(nsColor: .systemPurple),
        .white
    ]

    public init(fileURL: URL, isEmbedded: Bool = false, importedFrom: URL? = nil, requestedPageIndex: Binding<Int?> = .constant(nil), onPDFDropped: ((URL) -> Void)? = nil) {
        self.fileURL = fileURL
        self.isEmbedded = isEmbedded
        self.onPDFDropped = onPDFDropped
        self._requestedPageIndex = requestedPageIndex
        self._docState = State(initialValue: ViewerDocumentModel(url: fileURL, importedFrom: importedFrom))
    }

    /// Standalone PDF-only app never opens converted temporary copies.
    var isShowingConvertedCopy: Bool { false }

    /// What follows the page count in the window subtitle: save problems first, then unsaved state.
    var documentStatusSuffix: String {
        if docState.saveErrorMessage != nil { return " — Not saved" }
        if isShowingConvertedCopy { return docState.hasUnsavedAnnotations || docState.convertedCopyHasSessionEdits ? " — Converted copy, edited" : " — Converted copy" }
        return docState.hasUnsavedAnnotations ? " — Edited" : ""
    }
    
    /// The name to show for the document: the file the user opened, even when a converted copy is displayed.
    var documentDisplayURL: URL {
        isShowingConvertedCopy ? (docState.importSourceURL ?? docState.activeDocumentURL) : docState.activeDocumentURL
    }
    
    public var body: some View {
        GeometryReader { proxy in
            let availableWidth = proxy.size.width
            // Keep a manually reopened sidebar usable even at the 480 pt minimum.
            let minCanvasWidth: CGFloat = isEmbedded ? 300 : min(300, max(220, availableWidth - 257))
            let sidebarWidth: CGFloat = min(270, max(190, availableWidth * 0.35))
            
            VStack(spacing: 0) {
                // MARK: - 1. Toolbar
                // A standalone window has a real window toolbar (see `windowToolbar`). Embedded in PDF
                // Studio there is no window of its own, so the hand-built bar is drawn here instead.
                if isEmbedded {
                    ViewerSection { unifiedTopToolbar(width: availableWidth) }
                        .frame(width: availableWidth)
                        .zIndex(4)
                }
                
                // MARK: - 2. Native Preview.app-Style Markup Bar (Toggled by Markup button)
                if tools.isMarkupBarVisible {
                    ViewerSection { previewMarkupToolbar(width: availableWidth) }
                        .frame(width: availableWidth)
                        .zIndex(3)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                
                // MARK: - 3. Docked Search Bar (⌘F)
                if search.isSearchVisible {
                    ViewerSection { searchBarView }
                        .frame(width: availableWidth)
                        .zIndex(2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                
                if showsPageJump {
                    pageJumpBar
                }

                Divider()
                    .zIndex(1)
                
                // MARK: - 4. Main Body: Left Collapsible Sidebar + Central Full-Bleed Canvas
                // A standalone window uses a real split view, so the sidebar can be resized by dragging
                // its edge. Embedded in PDF Studio the sidebar keeps its fixed width.
                ViewerSplitContainer(usesNativeSplit: !isEmbedded) {
                    if sidebar.isSidebarVisible {
                        // Not in a ViewerSection: wrapped, its Thumbnails / Outline / Notes switch is laid out
                        // too wide and clipped. Its reads are taken inside the split container's body, so a
                        // toast or the page field still does not redraw it.
                        sidebarView
                            .frame(minWidth: isEmbedded ? sidebarWidth : 256, idealWidth: max(264, sidebarWidth), maxWidth: isEmbedded ? sidebarWidth : 440)
                            .background(NativeVisualEffectView(material: .sidebar, blendingMode: .behindWindow))
                            .transition(.move(edge: .leading).combined(with: .opacity))
                            .onDrop(of: [.fileURL, .pdf, .data, .item], delegate: PDFFileDropDelegate(
                                onDropURL: { droppedURL in
                                    loadDocument(for: droppedURL)
                                    onPDFDropped?(droppedURL)
                                }
                            ))
                        
                        if isEmbedded {
                            Divider()
                        }
                    }
                    
                    // Live Interactive PDF Canvas
                    ZStack(alignment: .bottom) {
                        ViewerSection { canvasArea }
                        ViewerSection { exportProgressAndToastLayer }
                    }
                    .frame(minWidth: minCanvasWidth, maxWidth: .infinity, maxHeight: .infinity)
                    // The page area takes all the room the split view has to give; the sidebar starts at
                    // its ideal width and only grows when the user drags the divider.
                    .layoutPriority(1)
                    .anchorPreference(key: CanvasBoundsKey.self, value: .bounds) { $0 }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        ViewerSection { shelfStrip }
                    }
                    .onDrop(of: [.fileURL, .pdf, .data, .item], delegate: PDFFileDropDelegate(
                        onDropURL: { droppedURL in
                            loadDocument(for: droppedURL)
                            onPDFDropped?(droppedURL)
                        }
                    ))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 256 pt sidebar + divider + 320 pt note and its 20 pt inset.
                .onChange(of: !isEmbedded && availableWidth < 597, initial: true) { _, compact in
                    sidebar.updateCompactLayout(compact)
                }
                // Keep the card out of split sizing. When the user explicitly
                // reopens a narrow sidebar, the card can extend over its edge.
                .overlayPreferenceValue(CanvasBoundsKey.self) { anchor in
                    GeometryReader { geometry in
                        let left = anchor.map { geometry[$0].minX } ?? 0
                        ViewerSection { notePopoverLayer }
                            .padding(.leading, max(0, min(left, geometry.size.width - 360)))
                    }
                }
            }
            .frame(width: availableWidth, height: proxy.size.height, alignment: .leading)
            .clipped()
        }
        .frame(minWidth: 480, minHeight: 360)
        .background {
            // Title and subtitle are set from their own small view, so a page turn or an edit
            // updates the title bar without drawing the rest of the window again.
            ViewerSection { windowTitleCarrier }
        }

        .toolbar {
            if !isEmbedded {
                windowToolbar
            }
        }
        .quickLookPreview(Bindable(feedback).quickLookURL)
        .sheet(isPresented: Bindable(sidebar).showBulkPasteSheet) {
            TOCBulkPasteSheetView(
                isPresented: Bindable(sidebar).showBulkPasteSheet,
                currentItemCount: sidebar.outlineNodes.count,
                onApply: { newItems, replaceExisting in
                    guard let doc = docState.pdfDocument else { return }
                    let newNodes = convertTOCItemsToNodes(newItems)
                    if replaceExisting {
                        self.sidebar.outlineNodes = newNodes
                    } else {
                        self.sidebar.outlineNodes.append(contentsOf: newNodes)
                    }
                    let allItems = flattenOutlineNodes(self.sidebar.outlineNodes)
                    _ = PDFOutlineEngine.shared.embedTOC(in: doc, items: allItems, prepareForFileWrite: false)
                    scheduleAutoSave(outlineOnly: true)
                    showToast(replaceExisting ? "✓ Loaded \(newItems.count) headings!" : "✓ Appended \(newItems.count) headings!")
                }
            )
        }
        .alert("Rename Heading", isPresented: Bindable(sidebar).showRenameAlert) {
            TextField("Heading Title", text: Bindable(sidebar).renameTargetTitle)
            Button("Rename") {
                commitRename()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Add Subheading", isPresented: Bindable(sidebar).showAddSubheadingAlert) {
            TextField("Subheading Title", text: Bindable(sidebar).newSubheadingTitle)
            Button("Add") {
                commitAddSubheading()
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: requestedPageIndex) { _, target in
            if let page = target, docState.pdfDocument != nil {
                requestedPageIndex = nil
                goToPage(page)
            }
        }
        .onAppear {
            registerViewerSession()
            // Load once. If SwiftUI shows this view again (for example after a window-tab switch),
            // keep the document, page and unsaved state that are already here.
            if docState.pdfDocument == nil && docState.loadErrorMessage == nil {
                loadDocument(for: fileURL)
            } else if let target = requestedPageIndex {
                requestedPageIndex = nil
                goToPage(target)
            }
            // Never stack a second pair of event monitors on top of a pair that is still installed.
            if let stale = tools.flagsMonitor {
                NSEvent.removeMonitor(stale)
                tools.flagsMonitor = nil
            }
            if let stale = tools.keyMonitor {
                NSEvent.removeMonitor(stale)
                tools.keyMonitor = nil
            }
            tools.flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                guard let myWindow = self.docState.primaryPDFView?.window, event.window === myWindow else {
                    return event
                }
                let shift = event.modifierFlags.contains(.shift)
                if self.tools.isShiftHeld != shift {
                    self.tools.isShiftHeld = shift
                }
                return event
            }
            tools.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Only process keyboard shortcuts if this specific viewer instance belongs to the window receiving the event!
                guard let myWindow = self.docState.primaryPDFView?.window,
                      event.window === myWindow,
                      myWindow.attachedSheet == nil else {
                    return event
                }

                let key = CustomPDFView.canonicalShortcutKey(for: event)
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let relevantFlags = flags.intersection([.command, .control, .option, .shift])

                // When the user is typing in ANY text field, search bar, inline PDF text editor, or sticky note popover,
                // never steal letters, Backspace/Delete, arrows, formatting shortcuts, or editing keys.
                // Only allow explicit document save (⌘S / ⇧⌘S), search next/prev while in Find (⌘G / ⇧⌘G), and popover Escape.
                if self.isUserTypingInTextInput(window: event.window) {
                    if relevantFlags == .command && key == "s" {
                        self.saveDocument()
                        return nil
                    }
                    if relevantFlags == [.command, .shift] && key == "s" {
                        self.saveCopyAs()
                        return nil
                    }
                    if self.isSearchFieldFocused,
                       (relevantFlags == .command || relevantFlags == [.command, .shift]),
                       key == "g" {
                        self.navigateSearch(forward: !relevantFlags.contains(.shift))
                        return nil
                    }
                    if event.keyCode == 53, relevantFlags.isEmpty,
                       let ov = (self.docState.primaryPDFView as? CustomPDFView)?.overlayView,
                       ov.inlineTextView != nil {
                        ov.endInlineEditing(commit: false)
                        return nil
                    }
                    if self.tools.activePopoverRecord != nil, event.keyCode == 53 {
                        self.tools.activePopoverRecord = nil
                        return nil
                    }
                    return event
                }

                // Cancellation: ⌘. (during export) and Esc (keyCode 53)
                if relevantFlags == .command && key == "." {
                    if self.feedback.isExporting {
                        self.cancelExport()
                        return nil
                    }
                }
                if event.keyCode == 53 && relevantFlags.isEmpty {
                    if self.feedback.isExporting {
                        self.cancelExport()
                        return nil
                    }
                    if self.handleEscapeKey() {
                        return nil
                    }
                }

                // Backspace (51) or Forward Delete (117): Delete selected figure, edited text layer, or annotation
                if (event.keyCode == 51 || event.keyCode == 117) && relevantFlags.isEmpty {
                    if self.handleDeleteKey() {
                        return nil
                    }
                }

                // Bare single-key shortcuts (no Command, Control, Option, or Shift held)
                if relevantFlags.isEmpty {
                    switch key {
                    case "h":
                        self.triggerHighlightOrToggleHighlighter()
                        return nil
                    case "u":
                        self.triggerUnderlineOrToggleUnderliner()
                        return nil
                    case "n":
                        self.toggleStickyNoteMode()
                        return nil
                    case "s":
                        self.toggleSnipMode()
                        return nil
                    case "e":
                        self.toggleImageEditMode()
                        return nil
                    case "t", "b":
                        self.toggleTextHotspots()
                        return nil
                    case "a":
                        self.toggleTextBoxMode()
                        return nil
                    case "f":
                        self.tools.isImageHotspotsVisible.toggle()
                        self.showToast(self.tools.isImageHotspotsVisible ? "🖼️ Figure Hotspots On" : "Figure Hotspots Off")
                        return nil
                    case "`":
                        self.tools.isLoupeActive.toggle()
                        self.showToast(self.tools.isLoupeActive ? "🔍 2.5× Loupe Active" : "Loupe Off")
                        return nil
                    default:
                        break
                    }

                    // Left Arrow (123) / Right Arrow (124) page navigation — only when page isn't horizontally scrollable
                    if event.keyCode == 123 || event.keyCode == 124 {
                        let isHorizontallyScrollable: Bool = {
                            guard let customView = self.docState.primaryPDFView as? CustomPDFView,
                                  let sv = customView.findScrollView(),
                                  let docView = sv.documentView else { return false }
                            return docView.frame.width > sv.contentView.bounds.width + 4.0
                        }()
                        if !isHorizontallyScrollable {
                            if event.keyCode == 123, self.docState.currentPageIndex > 0 {
                                self.goToPage(self.docState.currentPageIndex - 1)
                                return nil
                            } else if event.keyCode == 124, self.docState.currentPageIndex < self.docState.totalPages - 1 {
                                self.goToPage(self.docState.currentPageIndex + 1)
                                return nil
                            }
                        }
                    }
                }

                // Shift-only shortcuts
                if relevantFlags == .shift {
                    if key == "s" {
                        self.toggleMultiSelectMode()
                        return nil
                    }
                }

                // Option-only page navigation: ⌥↑ (Prev), ⌥↓ (Next)
                if relevantFlags == .option {
                    if event.keyCode == 126 {
                        self.goToPage(self.docState.currentPageIndex - 1)
                        return nil
                    }
                    if event.keyCode == 125 {
                        self.goToPage(self.docState.currentPageIndex + 1)
                        return nil
                    }
                }

                // Control+Tab / Control+Shift+Tab: Next / Previous Window Tab
                if event.keyCode == 48 {
                    if relevantFlags == .control {
                        event.window?.selectNextTab(nil)
                        return nil
                    }
                    if relevantFlags == [.control, .shift] {
                        event.window?.selectPreviousTab(nil)
                        return nil
                    }
                }

                // Command-only shortcuts
                if relevantFlags == .command {
                    // Navigation: ⌘↑ (First Page), ⌘↓ (Last Page)
                    if event.keyCode == 126 {
                        self.goToPage(0)
                        return nil
                    }
                    if event.keyCode == 125 {
                        self.goToPage(self.docState.totalPages - 1)
                        return nil
                    }

                    switch key {
                    case "c":
                        if (self.docState.primaryPDFView as? CustomPDFView)?.overlayView?.copyCurrentSelectionOrFigures() == true {
                            return nil
                        }
                    case "x":
                        if self.cutSelectedItem() {
                            return nil
                        }
                    case "v":
                        if self.pasteClipboardImageOntoCurrentSlide() {
                            return nil
                        }
                    case "d":
                        _ = self.duplicateSelectedItemOrBookmark()
                        return nil
                    case "s":
                        self.saveDocument()
                        return nil
                    case "f":
                        self.toggleSearch()
                        return nil
                    case "g":
                        self.navigateSearch(forward: true)
                        return nil
                    case "e":
                        self.exportSearchablePDF()
                        return nil
                    case "u":
                        self.triggerUnderlineOrToggleUnderliner()
                        return nil
                    case "0":
                        self.tools.isSmartFitActive = true
                        (self.docState.primaryPDFView as? CustomPDFView)?.applySmartScale(animated: true)
                        return nil
                    case "+", "=":
                        self.tools.isSmartFitActive = false
                        self.docState.primaryPDFView?.zoomIn(nil)
                        return nil
                    case "-":
                        self.tools.isSmartFitActive = false
                        self.docState.primaryPDFView?.zoomOut(nil)
                        return nil
                    case "1":
                        self.tools.isContinuousScroll = false
                        if let custom = self.docState.primaryPDFView as? CustomPDFView {
                            custom.setDisplayModeAnchored(.singlePage, smartFit: self.tools.isSmartFitActive)
                        } else {
                            self.docState.primaryPDFView?.displayMode = .singlePage
                        }
                        return nil
                    case "2":
                        self.tools.isContinuousScroll = true
                        if let custom = self.docState.primaryPDFView as? CustomPDFView {
                            custom.setDisplayModeAnchored(.singlePageContinuous, smartFit: self.tools.isSmartFitActive)
                        } else {
                            self.docState.primaryPDFView?.displayMode = .singlePageContinuous
                        }
                        return nil
                    case "r":
                        self.rotateCurrentPage(clockwise: true)
                        return nil
                    case "l":
                        self.rotateCurrentPage(clockwise: false)
                        return nil
                    case "t":
                        if !self.isEmbedded {
                            self.openNewPDFTab()
                            return nil
                        }
                    case "w":
                        if !self.isEmbedded, let window = event.window {
                            window.performClose(nil)
                            return nil
                        }
                    case "z":
                        // Reached only once no inline editor holds the keyboard: while one does,
                        // the typing guard above has already handed ⌘Z to that view's own undo
                        // stack. An open group would also make `undo()` raise, so it is refused.
                        let undoManager = self.documentUndoManagerForUndoCommand(in: event.window)
                        if undoManager?.canUndo == true {
                            undoManager?.undo()
                            self.scheduleAutoSave(figureOnly: !self.docState.hasPendingAnnotationEdits)
                            self.reloadAffectedAnnotationPages()
                            (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                            return nil
                        }
                    default:
                        break
                    }
                }

                // Shift + Command shortcuts
                if relevantFlags == [.command, .shift] {
                    switch key {
                    case "s":
                        self.saveCopyAs()
                        return nil
                    case "g":
                        self.navigateSearch(forward: false)
                        return nil
                    case "c":
                        self.copyCurrentSlideHD()
                        return nil
                    case "o":
                        self.runVisionOCR(enhanced: false)
                        return nil
                    case "e":
                        self.exportAllNativeImages()
                        return nil
                    case "d":
                        withAnimation(.easeInOut(duration: 0.18)) {
                            self.sidebar.isSidebarVisible.toggle()
                        }
                        return nil
                    case "f":
                        self.toggleFullScreen()
                        return nil
                    case "a":
                        self.toggleMarkupToolbar()
                        return nil
                    case "m":
                        self.mergeAllWindowsAction()
                        return nil
                    case "]":
                        event.window?.selectNextTab(nil)
                        return nil
                    case "[":
                        event.window?.selectPreviousTab(nil)
                        return nil
                    case "+", "=":
                        self.tools.isSmartFitActive = false
                        self.docState.primaryPDFView?.zoomIn(nil)
                        return nil
                    case "z":
                        let undoManager = self.documentUndoManagerForUndoCommand(in: event.window)
                        if undoManager?.canRedo == true {
                            undoManager?.redo()
                            self.scheduleAutoSave(figureOnly: !self.docState.hasPendingAnnotationEdits)
                            self.reloadAffectedAnnotationPages()
                            (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                            return nil
                        }
                    default:
                        break
                    }
                }

                // Option + Command shortcuts
                if relevantFlags == [.command, .option] {
                    switch key {
                    case "p":
                        self.openInApplePreview()
                        return nil
                    case "0":
                        self.tools.isSmartFitActive = false
                        (self.docState.primaryPDFView as? CustomPDFView)?.fitToWidth(animated: true)
                        return nil
                    case "c":
                        self.copyCurrentSlideText()
                        return nil
                    case "g":
                        if self.isEmbedded {
                            self.isPageInputFocused = true
                        } else {
                            // A toolbar field can be in overflow and unable to take focus.
                            self.pageJumpDraft = ""
                            self.showsPageJump = true
                            self.pageJumpFocused = true
                        }
                        return nil
                    case "1":
                        self.toggleSidebar(for: .thumbnails)
                        return nil
                    case "2":
                        self.toggleSidebar(for: .outline)
                        return nil
                    case "3":
                        self.toggleSidebar(for: .notes)
                        return nil
                    case "d":
                        withAnimation(.easeInOut(duration: 0.18)) {
                            self.sidebar.isSidebarVisible.toggle()
                        }
                        return nil
                    case "t":
                        event.window?.toggleTabBar(nil)
                        return nil
                    default:
                        break
                    }
                }

                // Option + Shift + Command shortcuts
                if relevantFlags == [.command, .option, .shift] {
                    if key == "o" {
                        self.runVisionOCR(enhanced: true)
                        return nil
                    }
                }

                // Control + Command shortcuts (macOS Preview standards)
                if relevantFlags == [.control, .command] {
                    switch key {
                    case "h":
                        self.triggerHighlightOrToggleHighlighter()
                        return nil
                    case "u":
                        self.triggerUnderlineOrToggleUnderliner()
                        return nil
                    case "n":
                        self.toggleStickyNoteMode()
                        return nil
                    case "t":
                        self.toggleTextBoxMode()
                        return nil
                    case "f":
                        self.toggleFullScreen()
                        return nil
                    default:
                        break
                    }
                }

                return event
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFAnnotationsDidChange)) { notif in
            // Filter out notifications from other documents/windows
            if let targetDoc = notif.object as? PDFDocument, targetDoc !== self.docState.pdfDocument {
                return
            }
            if let targetPage = notif.object as? PDFPage, targetPage.document !== self.docState.pdfDocument {
                return
            }
            if notif.object == nil, let win = self.docState.primaryPDFView?.window, !win.isKeyWindow {
                return
            }
            let isFigureOnly = (notif.userInfo?["figureOnly"] as? Bool) ?? false
            // The engine names the page it changed; anything else refreshes every page.
            let changedPage = (notif.object as? PDFPage).flatMap { page in
                self.docState.pdfDocument.map { $0.index(for: page) }
            }.flatMap { $0 == NSNotFound ? nil : $0 }
            self.scheduleAutoSave(figureOnly: isFigureOnly, annotationPage: changedPage)
            self.reloadDocumentAnnotations(page: changedPage)
            if let pIdx = changedPage, let document = self.docState.pdfDocument {
                let docKey = SlideThumbnailCache.key(for: document)
                SlideThumbnailCache.shared.invalidate(docKey: docKey, pageIndex: pIdx)
            }
            (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
            if let currentAnn = self.tools.activePopoverRecord?.annotation {
                let isStillInDoc = self.docState.pdfDocument?.page(at: self.tools.activePopoverRecord?.pageIndex ?? 0)?.annotations.contains(where: { $0 === currentAnn }) ?? false
                if !isStillInDoc {
                    self.tools.activePopoverRecord = nil
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFImageLayerDidChange)) { notif in
            guard let targetDoc = notif.object as? PDFDocument,
                  targetDoc === self.docState.pdfDocument,
                  let pageIndex = notif.userInfo?["pageIndex"] as? Int,
                  let page = targetDoc.page(at: pageIndex) else { return }

            let didMutate = (notif.userInfo?["didMutateDocument"] as? Bool) ?? true
            if didMutate, let store = PDFImageLayerStore.store(for: targetDoc) {
                var baseImages = (self.tools.pageHotspots[pageIndex] ?? []).filter { $0.kind == .image }
                if !self.tools.scanLedger.imagePages.contains(pageIndex) && baseImages.isEmpty {
                    // Populate untouched baseline hotspots once if user edited before background pre-scan completed.
                    baseImages = NativePDFExtractor.shared.imageHotspots(for: page, pageIndex: pageIndex)
                    self.tools.scanLedger.imagePages.insert(pageIndex)
                }
                let liveImages = store.liveImageHotspots(on: page, pageIndex: pageIndex, baseHotspots: baseImages)
                let hasLiveTextEdits = !store.textItems(onPage: pageIndex).isEmpty
                if hasLiveTextEdits {
                    // Text edits invalidate pre-edit `.text` / OCR hotspots on this page so search never returns stale pre-edit text.
                    self.tools.scanLedger.textPages.remove(pageIndex)
                    self.tools.ocredPages.remove(pageIndex)
                    self.tools.pageHotspots[pageIndex] = liveImages
                } else {
                    let existingText = (self.tools.pageHotspots[pageIndex] ?? []).filter { $0.kind == .text }
                    self.tools.pageHotspots[pageIndex] = liveImages + existingText
                }
            }
            (self.docState.primaryPDFView as? CustomPDFView)?.invalidateRenderedPage(at: pageIndex)
            if didMutate {
                let docKey = SlideThumbnailCache.key(for: targetDoc)
                SlideThumbnailCache.shared.invalidate(docKey: docKey, pageIndex: pageIndex)
                self.scheduleAutoSave(figureOnly: !self.docState.hasPendingAnnotationEdits)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSColorPanel.colorDidChangeNotification)) { _ in
            guard let myWindow = docState.primaryPDFView?.window,
                  (myWindow === NSApp.keyWindow || myWindow === NSApp.mainWindow) else {
                return
            }
            if tools.selectedTextAnnotationRecord != nil
                || tools.isAddTextBoxModeActive
                || tools.isInlineTextEditing
                || (docState.primaryPDFView as? CustomPDFView)?.overlayView?.selectedTextLayerItemID != nil {
                tools.activeTextColor = Color(nsColor: NSColorPanel.shared.color)
                applyActiveTextFormatting()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { notif in
            guard let um = notif.object as? UndoManager,
                  let myUM = self.docState.primaryPDFView?.window?.undoManager,
                  um === myUM else { return }
            self.scheduleAutoSave(figureOnly: !self.docState.hasPendingAnnotationEdits)
            self.reloadAffectedAnnotationPages()
            (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
            if let currentAnn = self.tools.activePopoverRecord?.annotation {
                let isStillInDoc = self.docState.pdfDocument?.page(at: self.tools.activePopoverRecord?.pageIndex ?? 0)?.annotations.contains(where: { $0 === currentAnn }) ?? false
                if !isStillInDoc {
                    self.tools.activePopoverRecord = nil
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange)) { notif in
            guard let um = notif.object as? UndoManager,
                  let myUM = self.docState.primaryPDFView?.window?.undoManager,
                  um === myUM else { return }
            self.scheduleAutoSave(figureOnly: !self.docState.hasPendingAnnotationEdits)
            self.reloadAffectedAnnotationPages()
            (self.docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
        }
        .onDisappear {
            flushActiveInlineTextEditing()
            if docState.hasUnsavedAnnotations {
                commitAnnotationsToDisk(showFeedback: false, closing: true)
            }
            persistViewerState()
            try? FileManager.default.removeItem(at: shelfFolder)
            if let customView = docState.primaryPDFView as? CustomPDFView {
                customView.onFigureCommand = nil
                customView.onPrewarmVisiblePages = nil
                customView.onAnnotationSelected = nil
                customView.onAnnotationAdded = nil
                customView.onTextAnnotationSelected = nil
                customView.onTextAnnotationDeselected = nil
                customView.onToolModeDeactivated = nil
                customView.onEditModeDismissed = nil
                customView.onInlineTextEditingChanged = nil
                customView.onMultiSelectHotspotsChanged = nil
                customView.onPDFDropped = nil
                customView.onHotspotClicked = nil
                customView.onSnipCopied = nil
                customView.onCustomToast = nil
                customView.onStitchCopied = nil
            }
            docState.primaryPDFView = nil
            PDFDocumentWindowManager.shared.unregisterSession(id: docState.sessionID)
            docState.autoSaveTask?.cancel()
            docState.autoSaveTask = nil
            docState.handoutDetectionTask?.cancel()
            docState.handoutDetectionTask = nil
            docState.searchPrewarmTask?.cancel()
            docState.searchPrewarmTask = nil
            docState.initialAnnotationScanTask?.cancel()
            docState.initialAnnotationScanTask = nil
            sidebar.reloadAnnotationsTask?.cancel()
            sidebar.reloadAnnotationsTask = nil
            tools.imagePreScanTask?.cancel()
            tools.imagePreScanTask = nil
            tools.textPreScanTask?.cancel()
            tools.textPreScanTask = nil
            if let monitor = tools.flagsMonitor {
                NSEvent.removeMonitor(monitor)
                tools.flagsMonitor = nil
            }
            if let km = tools.keyMonitor {
                NSEvent.removeMonitor(km)
                tools.keyMonitor = nil
            }
        }
        .onChange(of: fileURL) { _, newURL in
            loadDocument(for: newURL)
        }
        .onDrop(of: [.fileURL, .pdf, .data, .item], delegate: PDFFileDropDelegate(
            onDropURL: { droppedURL in
                loadDocument(for: droppedURL)
                onPDFDropped?(droppedURL)
            },
            isTargeted: Bindable(feedback).isDropTargeted
        ))
    }
}

// MARK: - Window sections
//
// Each part of the window is drawn by its own `ViewerSection`, so it is drawn again only when a value it
// reads changes: a toast redraws the toast, the Shift key the buttons that show it, the page field itself.
extension NativePDFDocumentViewer {
    /// The page area: the PDF view once the document is loaded, otherwise the loading or error message.
    var canvasArea: some View {
        ZStack {
            if let doc = docState.pdfDocument {
                PDFKitRepresentedView(
                    document: doc,
                    currentPageIndex: Bindable(docState).currentPageIndex,
                    isSnipModeActive: Bindable(tools).isSnipModeActive,
                    isLoupeActive: tools.isLoupeActive,
                    isContinuousScroll: tools.isContinuousScroll,
                    hotspots: tools.pageHotspots[docState.currentPageIndex] ?? [],
                    hotspotsByPage: tools.pageHotspots,
                    hotspotsRevision: tools.pageHotspotsRevision,
                    isImageHotspotsVisible: tools.isImageHotspotsVisible,
                    isTextHotspotsVisible: tools.isTextHotspotsVisible,
                    searchSelections: search.searchSelections,
                    activeSelection: search.activeSearchSelection,
                    searchMatchedHotspotIds: search.searchMatchedHotspotIds,
                    activeSearchHotspotId: search.activeSearchHotspotId,
                    isSmartFitActive: Bindable(tools).isSmartFitActive,
                    isHighlighterActive: tools.isHighlighterActive,
                    activeHighlightColor: tools.activeHighlightColor,
                    activeMarkupStyle: tools.activeMarkupStyle,
                    isAddNoteModeActive: tools.isAddNoteModeActive,
                    isAddTextBoxModeActive: tools.isAddTextBoxModeActive,
                    isImageEditModeActive: tools.isImageEditModeActive,
                    isMultiSelectModeActive: tools.isMultiSelectModeActive,
                    activeFontSize: tools.activeFontSize,
                    activeTextColor: NSColor(tools.activeTextColor),
                    activeIsBold: tools.activeIsBold,
                    activeIsItalic: tools.activeIsItalic,
                    activeTextAlignment: tools.activeAlignment,
                onViewCreated: { view in
                    self.docState.primaryPDFView = view
                    // The session registered from `onAppear`, before this view existed, and it
                    // identifies its window through this view. Until now nothing told the window
                    // manager the view had arrived, so the Document menu stayed switched off.
                    PDFDocumentWindowManager.shared.refreshActiveViewer()
                    self.refreshWindowToolbarLayout()
                    if let customView = view as? CustomPDFView {
                        customView.onFigureCommand = { command, hotspot, page in
                            self.performFigureCommand(command, hotspot: hotspot, page: page)
                        }
                        customView.onPrewarmVisiblePages = { pageIndices, priorityHotspot in
                            self.prewarmFigureBitmaps(forPages: pageIndices, priorityHotspot: priorityHotspot)
                        }
                    }
                    view.displayMode = tools.isContinuousScroll ? .singlePageContinuous : .singlePage
                },
                onSnipCopied: { provenance in
                    showToast("✓ Snip copied — \(provenance)")
                },
                onCustomToast: { msg in
                    showToast(msg)
                },
                onStitchCopied: { count in
                    showToast("✓ Stitched \(count) figures side-by-side to clipboard (3× Notion)!")
                },
                onMultiSelectHotspotsChanged: { hotspots in
                    self.syncShelfWithMultiSelectedHotspots(hotspots)
                },
                onHotspotClicked: { [weak doc] hotspot in
                    guard let doc else { return }
                    guard hotspot.kind == .image, let page = doc.page(at: hotspot.pageIndex) else {
                        showToast("✓ Text copied to clipboard!")
                        return
                    }
                    // Which tier served it, and the real pixel count behind it.
                    let report = NativePDFExtractor.shared.sourceReport(for: hotspot, on: page)
                    showToast("✓ Figure copied — \(report.label)")
                },
                onHotspotOCRRequested: { [weak doc] hotspot in
                    guard let doc else { return }
                    // The box belongs to its own page, which in continuous scroll is not always the current one.
                    guard let page = doc.page(at: hotspot.pageIndex),
                          let image = NativePDFExtractor.shared.extractImage(for: hotspot, on: page) else { return }
                    showToast("🔍 Running Vision Neural Engine OCR on figure...")
                    Task {
                        let elements = await VisionOCRManager.shared.recognizeTextElements(in: image)
                        guard !elements.isEmpty else {
                            await MainActor.run {
                                self.showToast("No text detected in this figure.")
                            }
                            return
                        }

                        // Project recognized line boxes from figure's visual orientation into canonical mediaBox coordinates
                        let mediaBox = page.bounds(for: .mediaBox)
                        let toDisplay = page.transform(for: .mediaBox)
                        let displayRect = mediaBox.applying(toDisplay).standardized
                        let figVisualRect = hotspot.pdfRect(in: mediaBox, rotation: page.rotation).applying(toDisplay).standardized
                        let figDisplayNorm = CGRect(
                            x: (figVisualRect.minX - displayRect.minX) / max(1, displayRect.width),
                            y: (displayRect.maxY - figVisualRect.maxY) / max(1, displayRect.height),
                            width: figVisualRect.width / max(1, displayRect.width),
                            height: figVisualRect.height / max(1, displayRect.height)
                        )
                        let liveTextSpots: [Hotspot] = elements.map { elem in
                            let elemDisplayNorm = CGRect(
                                x: figDisplayNorm.origin.x + elem.normalizedRect.origin.x * figDisplayNorm.width,
                                y: figDisplayNorm.origin.y + elem.normalizedRect.origin.y * figDisplayNorm.height,
                                width: elem.normalizedRect.size.width * figDisplayNorm.width,
                                height: elem.normalizedRect.size.height * figDisplayNorm.height
                            )
                            let mapped = Hotspot.normalizedMediaBoxRect(
                                fromDisplayNormalizedRect: elemDisplayNorm,
                                mediaBox: mediaBox,
                                transformToDisplay: toDisplay
                            )
                            return Hotspot(
                                pageIndex: hotspot.pageIndex,
                                x: mapped.origin.x,
                                y: mapped.origin.y,
                                width: mapped.size.width,
                                height: mapped.size.height,
                                kind: .text,
                                text: elem.text
                            )
                        }

                        let fullText = elements.map(\.text).joined(separator: "\n")
                        await MainActor.run {
                            // Copy full text to clipboard
                            let pb = NativePDFExtractor.activePasteboard
                            pb.clearContents()
                            pb.setString(fullText, forType: .string)

                            // Remove any existing text hotspots within or intersecting this figure before adding OCR text
                            var currentSpots = self.tools.pageHotspots[hotspot.pageIndex] ?? []
                            let figRect = hotspot.normalizedRect
                            currentSpots.removeAll(where: { spot in
                                spot.kind == .text && spot.normalizedRect.intersects(figRect)
                            })
                            currentSpots.append(contentsOf: liveTextSpots)
                            self.tools.pageHotspots[hotspot.pageIndex] = currentSpots
                            self.tools.isTextHotspotsVisible = true
                            self.showToast("✓ Live Text: \(elements.count) text lines ready to select (full text copied)!")
                        }
                    }
                },
                onPDFDropped: { droppedURL in
                    loadDocument(for: droppedURL)
                    onPDFDropped?(droppedURL)
                },
                onAnnotationSelected: { record in
                    if record.style == .note || record.style == .highlight || record.style == .underline || record.style == .strikeOut {
                        self.tools.activePopoverRecord = record
                    }
                },
                onAnnotationAdded: { record in
                    self.scheduleAutoSave(annotationPage: record.pageIndex)
                    self.reloadDocumentAnnotations(page: record.pageIndex)
                },
                onTextAnnotationSelected: { record in
                    self.tools.selectedTextAnnotationRecord = record
                    if let ann = record.annotation {
                        self.tools.activeFontSize = ann.font?.pointSize ?? 14.0
                        self.tools.activeTextColor = Color(nsColor: ann.fontColor ?? .black)
                        self.tools.activeAlignment = ann.alignment
                        self.tools.activeHasBackground = NativeFreeTextAnnotation.backgroundFill(of: ann).alphaComponent > 0.05
                        if let font = ann.font {
                            let traits = NSFontManager.shared.traits(of: font)
                            self.tools.activeIsBold = traits.contains(.boldFontMask)
                            self.tools.activeIsItalic = traits.contains(.italicFontMask)
                        }
                    }
                    self.tools.isMarkupBarVisible = true
                },
                onTextAnnotationDeselected: {
                    self.tools.selectedTextAnnotationRecord = nil
                },
                // A placement tool has done its one job and disarms itself. Edit Mode is the room
                // these tools work in, not one of them: clearing it here switched Edit Mode off
                // the moment a text box was placed, and the view's own `didSet` then closed the
                // editor that had just been opened for it. Edit Mode is left to its own control.
                onToolModeDeactivated: {
                    self.tools.isAddTextBoxModeActive = false
                    self.tools.isAddNoteModeActive = false
                    self.tools.isSnipModeActive = false
                    self.tools.isMultiSelectModeActive = false
                },
                onEditModeDismissed: {
                    self.tools.isImageEditModeActive = false
                },
                onInlineTextEditingChanged: { isEditing in
                    self.tools.isInlineTextEditing = isEditing
                }
            )
            .withPreviewSource(docState.backgroundDocument)
            .background(Color(NSColor.windowBackgroundColor))
            .clipped()
            .overlay {
                if tools.isImageEditModeActive {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.teal.opacity(0.75), lineWidth: 2.5)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if tools.isImageEditModeActive {
                    editModeBanner
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        } else if let loadError = docState.loadErrorMessage {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                Text("Couldn’t open “\(documentDisplayURL.lastPathComponent)”")
                    .font(.headline)
                Text(loadError)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Try Again") {
                    loadDocument(for: docState.activeDocumentURL)
                }
                .controlSize(.regular)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading document...")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        }
        .onChange(of: docState.currentPageIndex) { _, newIdx in
            if !isPageInputFocused {
                docState.pageInputText = "\(newIdx + 1)"
            }
            loadHotspotsForCurrentPage(debounceMilliseconds: 140)
        }
        .onChange(of: tools.isTextHotspotsVisible) { _, visible in
            if visible {
                ensureTextHotspotsLoaded()
            }
        }
        .onChange(of: tools.isContinuousScroll) { _, continuous in
            let targetMode: PDFDisplayMode = continuous ? .singlePageContinuous : .singlePage
            if let custom = docState.primaryPDFView as? CustomPDFView, custom.displayMode != targetMode {
                custom.setDisplayModeAnchored(targetMode, smartFit: tools.isSmartFitActive)
            } else if docState.primaryPDFView?.displayMode != targetMode {
                docState.primaryPDFView?.displayMode = targetMode
            }
        }
    }

    private var pageJumpBar: some View {
        HStack(spacing: 8) {
            Text("Go to page")
            TextField("\(docState.currentPageIndex + 1)", text: $pageJumpDraft)
                .frame(width: 76)
                .accessibilityLabel("Go to page")
                .focused($pageJumpFocused)
                .onSubmit { finishPageJump(commit: true) }
                .onExitCommand { finishPageJump(commit: false) }
            Text("of \(docState.totalPages)").foregroundStyle(.secondary)
            Button("Go") { finishPageJump(commit: true) }
            Button("Cancel") { finishPageJump(commit: false) }
        }
        .controlSize(.small)
        .padding(.vertical, 6)
        .onChange(of: pageJumpFocused) { _, focused in
            if !focused { showsPageJump = false }
        }
    }

    private func finishPageJump(commit: Bool) {
        if commit {
            docState.pageInputText = pageJumpDraft
            commitPageInput()
        }
        showsPageJump = false
        pageJumpFocused = false
        if let view = docState.primaryPDFView { view.window?.makeFirstResponder(view) }
    }

    /// Unmistakable floating pill banner shown on the canvas while Slide Edit Mode (`E`) is active.
    private var editModeBanner: some View {
        ViewThatFits(in: .horizontal) {
            editModeControls(compact: false).fixedSize()
            editModeControls(compact: true).labelStyle(.iconOnly).fixedSize()
        }
        .padding(.horizontal, 4)
    }

    private func editModeControls(compact: Bool) -> some View {
        HStack(spacing: compact ? 9 : 10) {
            if !compact {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.teal)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text("Edit Mode")
                        .font(.system(size: 12, weight: .bold))
                }
                Divider().frame(height: 14)
            }

            Button {
                toggleTextBoxClickToPlaceMode()
            } label: {
                Label("Add Text", systemImage: "textformat")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tools.isAddTextBoxModeActive ? Color.accentColor : Color.primary.opacity(0.92))
            }
            .buttonStyle(.borderless)
            .accessibilityValue(tools.isAddTextBoxModeActive ? "On" : "Off")
            .help("Click anywhere on the slide to place a text box [A]")

            Button {
                if !pasteClipboardImageOntoCurrentSlide() {
                    showToast("Clipboard has no image to paste")
                }
            } label: {
                Label("Paste Image", systemImage: "photo.badge.plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.92))
            }
            .buttonStyle(.borderless)
            .help("Paste image from clipboard onto this slide [⌘V]")

            Button {
                toggleTextHotspots()
            } label: {
                Label(
                    tools.isTextHotspotsVisible ? "Text Blocks On" : "Edit PDF Text",
                    systemImage: tools.isTextHotspotsVisible ? "text.viewfinder" : "pencil.line"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tools.isTextHotspotsVisible ? Color.orange : Color.primary)
            }
            .buttonStyle(.borderless)
            .help("Show clickable text blocks on this slide so you can edit existing PDF text in place [T]")

            Divider().frame(height: 14)

            Button {
                toggleImageEditMode()
            } label: {
                Text("Done")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color(.sRGB, red: 0, green: 0.36, blue: 0.38), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Exit Edit Mode with Escape or E")
            .help("Exit Edit Mode [Esc or E]")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.teal.opacity(0.65), lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
    }

    /// Floating editor card of the selected sticky note or annotated highlight.
    @ViewBuilder
    var notePopoverLayer: some View {
        // Floating Pop-out Note Editor Card (Sticky Notes, Highlights & Underlines, positioned away from annotation)
        if let activeRecord = tools.activePopoverRecord,
           activeRecord.style == .note || activeRecord.style == .highlight || activeRecord.style == .underline || activeRecord.style == .strikeOut {
            let isAnnotationOnRightSide: Bool = {
                if let pg = activeRecord.page ?? docState.pdfDocument?.page(at: activeRecord.pageIndex) {
                    let midX = pg.bounds(for: .mediaBox).midX
                    return activeRecord.rect.midX > midX
                }
                return false
            }()

            StudentNotePopoverView(
                record: Bindable(tools).activePopoverRecord,
                onColorChanged: { newColor in
                    if let ann = tools.activePopoverRecord?.annotation {
                        PDFAnnotationEngine.shared.updateAnnotationColor(ann, color: newColor)
                        scheduleAutoSave(annotationPage: tools.activePopoverRecord?.pageIndex)
                        (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                        debouncedReloadAnnotations(page: tools.activePopoverRecord?.pageIndex)
                    }
                },
                onTextChanged: { newText in
                    if let ann = tools.activePopoverRecord?.annotation {
                        PDFAnnotationEngine.shared.updateAnnotationContents(ann, text: newText, autoResize: true, notify: false)
                        scheduleAutoSave(annotationPage: tools.activePopoverRecord?.pageIndex)
                        (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                        debouncedReloadAnnotations(page: tools.activePopoverRecord?.pageIndex)
                    }
                },
                onFormattingChanged: { textColor, fontSize, isBold, isItalic, alignment, hasBackground in
                    if let ann = tools.activePopoverRecord?.annotation {
                        PDFAnnotationEngine.shared.updateFreeTextFormatting(
                            ann,
                            textColor: textColor,
                            fontSize: fontSize,
                            isBold: isBold,
                            isItalic: isItalic,
                            alignment: alignment,
                            hasBackground: hasBackground
                        )
                        scheduleAutoSave(annotationPage: tools.activePopoverRecord?.pageIndex)
                        (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                        debouncedReloadAnnotations(page: tools.activePopoverRecord?.pageIndex)
                    }
                },
                onDelete: {
                    if let rec = tools.activePopoverRecord,
                       let ann = rec.annotation,
                       let pg = rec.page ?? docState.pdfDocument?.page(at: rec.pageIndex) {
                        PDFAnnotationEngine.shared.removeAnnotation(ann, from: pg, undoManager: docState.primaryPDFView?.window?.undoManager)
                        scheduleAutoSave(annotationPage: rec.pageIndex)
                        reloadDocumentAnnotations(page: rec.pageIndex)
                        (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                        showToast("✓ Annotation removed")
                    }
                },
                onClose: {
                    let page = tools.activePopoverRecord?.pageIndex
                    tools.activePopoverRecord = nil
                    reloadDocumentAnnotations(page: page)
                }
            )
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isAnnotationOnRightSide ? .topLeading : .topTrailing)
            .transition(.asymmetric(insertion: .scale(scale: 0.95).combined(with: .opacity), removal: .opacity))
            .zIndex(10)
        }
    }

    /// Export progress with its Cancel button, or else the current toast.
    @ViewBuilder
    var exportProgressAndToastLayer: some View {
        // Floating Export Progress & Cancellation HUD
        if feedback.isExporting {
            HStack(spacing: 12) {
                ProgressView(value: max(0.01, feedback.exportProgress), total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(width: 140)

                Text(feedback.exportStatus.isEmpty ? "Exporting..." : feedback.exportStatus)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Button {
                    cancelExport()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.circle.fill")
                        Text("Cancel")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.85))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Cancel export without saving partial files [⎋ or ⌘.]")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(NSColor.windowBackgroundColor).opacity(0.96))
                    .shadow(color: .black.opacity(0.28), radius: 12, x: 0, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let toast = feedback.toastMessage {
            // Floating Toast
            Text(toast)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.85))
                        .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 4)
                )
                .padding(.bottom, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Figures collected on the shelf, along the bottom of the page area.
    @ViewBuilder
    var shelfStrip: some View {
        if !feedback.shelfItems.isEmpty {
            FigureShelfView(
                items: feedback.shelfItems,
                onCopy: { copyShelfItem($0) },
                onPlaceOnSlide: { placeShelfItemOnCurrentSlide($0) },
                onQuickLook: { feedback.quickLookURL = $0.fileURL },
                onRemove: { removeShelfItem($0) },
                onGoToPage: { goToPage($0.pageIndex) },
                onCopyAll: { copyShelfSideBySide() },
                onCopyVertical: { copyShelfVertical() },
                onCopyGrid: { copyShelfGrid() },
                onSaveAll: { saveShelfToFolder() },
                onClear: { clearShelf() }
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Carries the window title and subtitle up to the window (standalone viewer only).
    var windowTitleCarrier: some View {
        Color.clear
            .navigationTitle(isEmbedded ? "" : documentDisplayURL.lastPathComponent)
            .navigationSubtitle(isEmbedded ? "" : windowSubtitle)
    }
}

/// A part of the viewer window drawn by a view of its own. SwiftUI records which observable values a
/// view reads while it is drawn, so wrapping a part in a section confines its updates to that part.
struct ViewerSection<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder _ content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}

private struct CanvasBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
