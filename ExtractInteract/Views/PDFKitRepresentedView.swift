import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

/// Native AppKit PDFKit representable wrapper providing zero-lag continuous/single-page scrolling,
/// two-way synchronized page binding, retina vector rendering,
/// interactive clickable image/text hotspots across all visible pages,
/// magnifying loupe, and freehand 3× Retina snip tool.
public struct PDFKitRepresentedView: NSViewRepresentable {
    public let document: PDFDocument?
    private weak var previewSource: PDFBackgroundDocument?

    func withPreviewSource(_ source: PDFBackgroundDocument?) -> Self {
        var copy = self
        copy.previewSource = source
        return copy
    }

    @Binding public var currentPageIndex: Int
    @Binding public var isSnipModeActive: Bool
    public var isLoupeActive: Bool = false
    public var isContinuousScroll: Bool = false
    public var hotspots: [Hotspot] = []
    public var hotspotsByPage: [Int: [Hotspot]] = [:]
    /// Changes whenever `hotspotsByPage` changes, so an update can skip comparing the boxes themselves.
    /// Nil compares the boxes on every update.
    public var hotspotsRevision: Int? = nil
    public var isImageHotspotsVisible: Bool = true
    public var isTextHotspotsVisible: Bool = false
    public var searchSelections: [PDFSelection] = []
    public var activeSelection: PDFSelection? = nil
    public var searchMatchedHotspotIds: Set<UUID> = []
    public var activeSearchHotspotId: UUID? = nil
    @Binding public var isSmartFitActive: Bool
    public var isHighlighterActive: Bool = false
    public var activeHighlightColor: StudentHighlightColor = .yellow
    public var activeMarkupStyle: StudentMarkupStyle = .highlight
    public var isAddNoteModeActive: Bool = false
    public var isAddTextBoxModeActive: Bool = false
    public var isImageEditModeActive: Bool = false
    public var isMultiSelectModeActive: Bool = false
    public var activeFontSize: CGFloat = 14.0
    public var activeTextColor: NSColor = .black
    public var activeIsBold: Bool = false
    public var activeIsItalic: Bool = false
    public var activeTextAlignment: NSTextAlignment = .left
    public var onViewCreated: ((PDFView) -> Void)?
    /// Carries the snip's source tier and true pixel size, e.g. "Authentic 1440×1080".
    public var onSnipCopied: ((String) -> Void)?
    public var onCustomToast: ((String) -> Void)?
    public var onStitchCopied: ((Int) -> Void)?
    public var onMultiSelectHotspotsChanged: (([Hotspot]) -> Void)?
    public var onHotspotClicked: ((Hotspot) -> Void)?
    public var onHotspotOCRRequested: ((Hotspot) -> Void)?
    public var onPDFDropped: ((URL) -> Void)?
    public var onAnnotationSelected: ((StudentAnnotationRecord) -> Void)?
    public var onAnnotationAdded: ((StudentAnnotationRecord) -> Void)?
    public var onTextAnnotationSelected: ((StudentAnnotationRecord) -> Void)?
    public var onTextAnnotationDeselected: (() -> Void)?
    public var onToolModeDeactivated: (() -> Void)?
    public var onEditModeDismissed: (() -> Void)?
    public var onInlineTextEditingChanged: ((Bool) -> Void)?



    public init(
        document: PDFDocument?,
        currentPageIndex: Binding<Int>,
        isSnipModeActive: Binding<Bool> = .constant(false),
        isLoupeActive: Bool = false,
        isContinuousScroll: Bool = false,
        hotspots: [Hotspot] = [],
        hotspotsByPage: [Int: [Hotspot]] = [:],
        hotspotsRevision: Int? = nil,
        isImageHotspotsVisible: Bool = true,
        isTextHotspotsVisible: Bool = false,
        searchSelections: [PDFSelection] = [],
        activeSelection: PDFSelection? = nil,
        searchMatchedHotspotIds: Set<UUID> = [],
        activeSearchHotspotId: UUID? = nil,
        isSmartFitActive: Binding<Bool> = .constant(true),
        isHighlighterActive: Bool = false,
        activeHighlightColor: StudentHighlightColor = .yellow,
        activeMarkupStyle: StudentMarkupStyle = .highlight,
        isAddNoteModeActive: Bool = false,
        isAddTextBoxModeActive: Bool = false,
        isImageEditModeActive: Bool = false,
        isMultiSelectModeActive: Bool = false,
        activeFontSize: CGFloat = 14.0,
        activeTextColor: NSColor = .black,
        activeIsBold: Bool = false,
        activeIsItalic: Bool = false,
        activeTextAlignment: NSTextAlignment = .left,
        onViewCreated: ((PDFView) -> Void)? = nil,
        onSnipCopied: ((String) -> Void)? = nil,
        onCustomToast: ((String) -> Void)? = nil,
        onStitchCopied: ((Int) -> Void)? = nil,
        onMultiSelectHotspotsChanged: (([Hotspot]) -> Void)? = nil,
        onHotspotClicked: ((Hotspot) -> Void)? = nil,
        onHotspotOCRRequested: ((Hotspot) -> Void)? = nil,
        onPDFDropped: ((URL) -> Void)? = nil,
        onAnnotationSelected: ((StudentAnnotationRecord) -> Void)? = nil,
        onAnnotationAdded: ((StudentAnnotationRecord) -> Void)? = nil,
        onTextAnnotationSelected: ((StudentAnnotationRecord) -> Void)? = nil,
        onTextAnnotationDeselected: (() -> Void)? = nil,
        onToolModeDeactivated: (() -> Void)? = nil,
        onEditModeDismissed: (() -> Void)? = nil,
        onInlineTextEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self.document = document
        self._currentPageIndex = currentPageIndex
        self._isSnipModeActive = isSnipModeActive
        self.isLoupeActive = isLoupeActive
        self.isContinuousScroll = isContinuousScroll
        self.hotspots = hotspots
        self.hotspotsByPage = hotspotsByPage
        self.hotspotsRevision = hotspotsRevision
        self.isImageHotspotsVisible = isImageHotspotsVisible
        self.isTextHotspotsVisible = isTextHotspotsVisible
        self.searchSelections = searchSelections
        self.activeSelection = activeSelection
        self.searchMatchedHotspotIds = searchMatchedHotspotIds
        self.activeSearchHotspotId = activeSearchHotspotId
        self._isSmartFitActive = isSmartFitActive
        self.isHighlighterActive = isHighlighterActive
        self.activeHighlightColor = activeHighlightColor
        self.activeMarkupStyle = activeMarkupStyle
        self.isAddNoteModeActive = isAddNoteModeActive
        self.isAddTextBoxModeActive = isAddTextBoxModeActive
        self.isImageEditModeActive = isImageEditModeActive
        self.isMultiSelectModeActive = isMultiSelectModeActive
        self.activeFontSize = activeFontSize
        self.activeTextColor = activeTextColor
        self.activeIsBold = activeIsBold
        self.activeIsItalic = activeIsItalic
        self.activeTextAlignment = activeTextAlignment
        self.onViewCreated = onViewCreated
        self.onSnipCopied = onSnipCopied
        self.onCustomToast = onCustomToast
        self.onStitchCopied = onStitchCopied
        self.onMultiSelectHotspotsChanged = onMultiSelectHotspotsChanged
        self.onHotspotClicked = onHotspotClicked
        self.onHotspotOCRRequested = onHotspotOCRRequested
        self.onPDFDropped = onPDFDropped
        self.onAnnotationSelected = onAnnotationSelected
        self.onAnnotationAdded = onAnnotationAdded
        self.onTextAnnotationSelected = onTextAnnotationSelected
        self.onTextAnnotationDeselected = onTextAnnotationDeselected
        self.onToolModeDeactivated = onToolModeDeactivated
        self.onEditModeDismissed = onEditModeDismissed
        self.onInlineTextEditingChanged = onInlineTextEditingChanged
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> CustomPDFView {
        let pdfView = CustomPDFView()
        pdfView.displayMode = isContinuousScroll ? .singlePageContinuous : .singlePage
        pdfView.autoScales = false
        pdfView.displaysPageBreaks = true
        pdfView.displayBox = .mediaBox
        pdfView.backgroundColor = NSColor.windowBackgroundColor

        // The callbacks are installed once and always reach the latest closures through
        // `coordinator.parent`, which every update refreshes.
        let coordinator = context.coordinator
        pdfView.viewerCoordinator = coordinator
        pdfView.onSnipCopied = { [weak coordinator] provenance in
            DispatchQueue.main.async {
                coordinator?.parent.isSnipModeActive = false
                coordinator?.parent.onSnipCopied?(provenance)
            }
        }
        pdfView.onCustomToast = { [weak coordinator] message in
            DispatchQueue.main.async {
                coordinator?.parent.onCustomToast?(message)
            }
        }
        pdfView.onStitchCopied = { [weak coordinator] count in
            DispatchQueue.main.async {
                coordinator?.parent.onStitchCopied?(count)
            }
        }
        pdfView.onMultiSelectHotspotsChanged = { [weak coordinator] hotspots in
            DispatchQueue.main.async {
                coordinator?.parent.onMultiSelectHotspotsChanged?(hotspots)
            }
        }
        pdfView.onHotspotClicked = { [weak coordinator] hotspot in
            coordinator?.parent.onHotspotClicked?(hotspot)
        }
        pdfView.onHotspotOCRRequested = { [weak coordinator] hotspot in
            coordinator?.parent.onHotspotOCRRequested?(hotspot)
        }
        pdfView.onPDFDropped = { [weak coordinator] droppedURL in
            coordinator?.parent.onPDFDropped?(droppedURL)
        }
        pdfView.onAnnotationSelected = { [weak coordinator] record in
            coordinator?.parent.onAnnotationSelected?(record)
        }
        pdfView.onAnnotationAdded = { [weak coordinator] record in
            coordinator?.parent.onAnnotationAdded?(record)
        }
        pdfView.onTextAnnotationSelected = { [weak coordinator] record in
            coordinator?.parent.onTextAnnotationSelected?(record)
        }
        pdfView.onTextAnnotationDeselected = { [weak coordinator] in
            coordinator?.parent.onTextAnnotationDeselected?()
        }
        pdfView.onToolModeDeactivated = { [weak coordinator] in
            coordinator?.parent.onToolModeDeactivated?()
        }
        pdfView.onEditModeDismissed = { [weak coordinator] in
            coordinator?.parent.onEditModeDismissed?()
        }
        pdfView.onInlineTextEditingChanged = { [weak coordinator] isEditing in
            coordinator?.parent.onInlineTextEditingChanged?(isEditing)
        }

        pdfView.isLoupeActive = isLoupeActive
        pdfView.isHighlighterActive = isHighlighterActive
        pdfView.activeHighlightColor = activeHighlightColor
        pdfView.activeMarkupStyle = activeMarkupStyle
        pdfView.isAddNoteModeActive = isAddNoteModeActive
        pdfView.isAddTextBoxModeActive = isAddTextBoxModeActive
        pdfView.isImageEditModeActive = isImageEditModeActive
        pdfView.isMultiSelectModeActive = isMultiSelectModeActive
        pdfView.activeFontSize = activeFontSize
        pdfView.activeTextColor = activeTextColor
        pdfView.activeIsBold = activeIsBold
        pdfView.activeIsItalic = activeIsItalic
        pdfView.activeTextAlignment = activeTextAlignment

        if let document = document {
            pdfView.document = document
            pdfView.previewSource = previewSource
            if currentPageIndex >= 0 && currentPageIndex < document.pageCount,
               let page = document.page(at: currentPageIndex) {
                pdfView.go(to: page)
                if isSmartFitActive {
                    pdfView.applySmartScale(for: page)
                }
            }
        }
        // The view has been taken to this page already, so the first update must not read the
        // same index as a fresh request and jump again. Install notifications afterward so the
        // transient page-0 notification fired by `pdfView.document = document` does not clobber
        // a remembered non-zero opening page index.
        coordinator.lastRequestedPageIndex = currentPageIndex
        context.coordinator.setupNotifications(for: pdfView)

        DispatchQueue.main.async { [weak pdfView, onViewCreated] in
            guard let pdfView, !pdfView.hasClosedManagedWindow else { return }
            onViewCreated?(pdfView)
        }

        return pdfView
    }

    public func updateNSView(_ pdfView: CustomPDFView, context: Context) {
        guard !pdfView.hasClosedManagedWindow else { return }
        let coordinator = context.coordinator
        // The callbacks installed in makeNSView read their closures from here.
        coordinator.parent = self
        let documentChanges = pdfView.document !== document

        // Only what changed is sent on: several of these redraw the overlay or the page when set.
        if pdfView.isSnipModeActive != isSnipModeActive {
            pdfView.isSnipModeActive = isSnipModeActive
        }

        // Boxes: with a revision, they are handed over only when it or the page changes, instead of
        // comparing every page's boxes on every update.
        if let revision = hotspotsRevision {
            if documentChanges || coordinator.appliedHotspotsRevision != revision || coordinator.appliedHotspotsPage != currentPageIndex {
                coordinator.appliedHotspotsRevision = revision
                coordinator.appliedHotspotsPage = currentPageIndex
                pdfView.hotspots = hotspots
                pdfView.hotspotsByPage = hotspotsByPage
            }
        } else {
            pdfView.hotspots = hotspots
            pdfView.hotspotsByPage = hotspotsByPage
        }
        if pdfView.isImageHotspotsVisible != isImageHotspotsVisible { pdfView.isImageHotspotsVisible = isImageHotspotsVisible }
        if pdfView.isTextHotspotsVisible != isTextHotspotsVisible { pdfView.isTextHotspotsVisible = isTextHotspotsVisible }
        if pdfView.isSmartFitActive != isSmartFitActive { pdfView.isSmartFitActive = isSmartFitActive }
        if pdfView.isLoupeActive != isLoupeActive { pdfView.isLoupeActive = isLoupeActive }
        if pdfView.isHighlighterActive != isHighlighterActive { pdfView.isHighlighterActive = isHighlighterActive }
        if pdfView.activeHighlightColor != activeHighlightColor { pdfView.activeHighlightColor = activeHighlightColor }
        if pdfView.activeMarkupStyle != activeMarkupStyle { pdfView.activeMarkupStyle = activeMarkupStyle }
        if pdfView.isAddNoteModeActive != isAddNoteModeActive { pdfView.isAddNoteModeActive = isAddNoteModeActive }
        if pdfView.isAddTextBoxModeActive != isAddTextBoxModeActive { pdfView.isAddTextBoxModeActive = isAddTextBoxModeActive }
        if pdfView.isImageEditModeActive != isImageEditModeActive { pdfView.isImageEditModeActive = isImageEditModeActive }
        if pdfView.isMultiSelectModeActive != isMultiSelectModeActive { pdfView.isMultiSelectModeActive = isMultiSelectModeActive }
        if pdfView.activeFontSize != activeFontSize { pdfView.activeFontSize = activeFontSize }
        if pdfView.activeTextColor != activeTextColor { pdfView.activeTextColor = activeTextColor }
        if pdfView.activeIsBold != activeIsBold { pdfView.activeIsBold = activeIsBold }
        if pdfView.activeIsItalic != activeIsItalic { pdfView.activeIsItalic = activeIsItalic }
        if pdfView.activeTextAlignment != activeTextAlignment { pdfView.activeTextAlignment = activeTextAlignment }

        // Sync search highlights & active selection (Zero flicker, rock-solid highlight)
        // Setting the highlighted selections redraws the page, so only a different set is sent.
        if documentChanges || !coordinator.appliedSearchSelections.elementsEqual(searchSelections, by: ===) {
            coordinator.appliedSearchSelections = searchSelections
            pdfView.highlightedSelections = searchSelections
        }
        
        let isSelectionDifferent: Bool = {
            switch (coordinator.lastAppliedSelection, activeSelection) {
            case (nil, nil):
                return false
            case (nil, .some), (.some, nil):
                return true
            case let (last?, current?):
                if last === current { return false }
                if last.string != current.string || last.pages != current.pages { return true }
                return last.pages.contains { page in
                    let ra = last.bounds(for: page)
                    let rb = current.bounds(for: page)
                    return abs(ra.origin.x - rb.origin.x) > 0.5
                        || abs(ra.origin.y - rb.origin.y) > 0.5
                        || abs(ra.size.width - rb.size.width) > 0.5
                        || abs(ra.size.height - rb.size.height) > 0.5
                }
            }
        }()

        if isSelectionDifferent {
            context.coordinator.lastAppliedSelection = activeSelection
            if let sel = activeSelection {
                pdfView.setCurrentSelection(sel, animate: false)
                pdfView.go(to: sel)
            } else {
                pdfView.clearSelection()
            }
        }
        if pdfView.searchMatchedHotspotIds != searchMatchedHotspotIds { pdfView.searchMatchedHotspotIds = searchMatchedHotspotIds }
        if pdfView.activeSearchHotspotId != activeSearchHotspotId { pdfView.activeSearchHotspotId = activeSearchHotspotId }

        // Update document if changed
        if pdfView.document !== document {
            coordinator.lastRequestedPageIndex = currentPageIndex
            coordinator.lastAppliedSelection = nil
            coordinator.appliedSearchSelections = []
            coordinator.appliedHotspotsRevision = nil
            coordinator.appliedHotspotsPage = nil
            coordinator.lastObservedBoundsSize = .zero
            pdfView.performAnchoredViewportChange {
                pdfView.document = document
                pdfView.displayMode = isContinuousScroll ? .singlePageContinuous : .singlePage
                pdfView.displaysPageBreaks = true
                pdfView.autoScales = false
                pdfView.displayBox = .mediaBox
                if let doc = document, currentPageIndex < doc.pageCount,
                   let page = doc.page(at: max(0, currentPageIndex)) {
                    pdfView.go(to: page)
                    if isSmartFitActive {
                        pdfView.applySmartScale(for: page)
                    } else {
                        pdfView.centerHorizontally()
                    }
                }
            }
            DispatchQueue.main.async { [weak pdfView, onViewCreated] in
                guard let pdfView, !pdfView.hasClosedManagedWindow else { return }
                onViewCreated?(pdfView)
            }
        }

        if pdfView.previewSource !== previewSource { pdfView.previewSource = previewSource }

        // Sync display mode (Single Page vs Continuous Scroll)
        let targetDisplayMode: PDFDisplayMode = isContinuousScroll ? .singlePageContinuous : .singlePage
        if pdfView.displayMode != targetDisplayMode {
            pdfView.setDisplayModeAnchored(targetDisplayMode, smartFit: isSmartFitActive)
        }

        // A programmatic page jump happens only when somebody actually asked for a different page.
        //
        // `currentPageIndex` travels one runloop turn behind the view: the viewport reports a new
        // page synchronously but publishes it asynchronously, so an unrelated SwiftUI update in
        // that gap arrives carrying the *previous* index. Comparing that stale value against the
        // view and jumping is what used to drag the document backwards on every click, and jump a
        // whole page when a tool was switched off. Only a change in the requested index since the
        // last update means the user or the app asked to go somewhere.
        let requestedPageIndex = currentPageIndex
        let requestChanged = (coordinator.lastRequestedPageIndex != requestedPageIndex)
        coordinator.lastRequestedPageIndex = requestedPageIndex
        let activeSelectionTargetsRequestedPage: Bool = {
            guard let sel = activeSelection,
                  let doc = pdfView.document,
                  requestedPageIndex >= 0,
                  requestedPageIndex < doc.pageCount,
                  let p = doc.page(at: requestedPageIndex) else { return false }
            return sel.pages.contains(p)
        }()
        if requestChanged,
           !activeSelectionTargetsRequestedPage,
           let doc = pdfView.document,
           requestedPageIndex >= 0, requestedPageIndex < doc.pageCount,
           Coordinator.visiblePageIndex(of: pdfView) != requestedPageIndex,
           let targetPage = doc.page(at: requestedPageIndex) {
            pdfView.go(to: targetPage)
            if isSmartFitActive {
                pdfView.applySmartScale(for: targetPage)
            }
        }
    }

    public static func dismantleNSView(_ pdfView: CustomPDFView, coordinator: Coordinator) {
        guard pdfView.hasClosedManagedWindow else { return }
        // SwiftUI can retain the final coordinator while animations settle. Its
        // parent is a value copy containing the document and all the callbacks.
        coordinator.releaseClosedViewer()
    }

    public final class Coordinator: NSObject {
        var parent: PDFKitRepresentedView

        @MainActor func releaseClosedViewer() {
            parent = PDFKitRepresentedView(document: nil, currentPageIndex: .constant(0))
            appliedSearchSelections = []
            lastAppliedSelection = nil
        }
        /// The page index the last `updateNSView` was asked for, so a repeat of the same request
        /// is not mistaken for a new one. `nil` until the view has been handed a document.
        var lastRequestedPageIndex: Int? = nil
        var lastAppliedSelection: PDFSelection? = nil
        var appliedSearchSelections: [PDFSelection] = []
        var appliedHotspotsRevision: Int? = nil
        var appliedHotspotsPage: Int? = nil
        var lastObservedBoundsSize: CGSize = .zero
        private var notificationObservers: [NSObjectProtocol] = []

        init(_ parent: PDFKitRepresentedView) {
            self.parent = parent
        }

        private func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        /// The page the viewer is actually showing.
        ///
        /// Continuous scroll shows several pages at once, so the page a reader means is the one
        /// under the middle of the viewport, not PDFKit's `currentPage` (the topmost visible one).
        /// The side that reports the page and the side that jumps to one must use the same answer:
        /// while they disagreed, the two routinely differed by one and pulled the document back and
        /// forth between them.
        static func visiblePageIndex(of pv: PDFView) -> Int? {
            guard let doc = pv.document else { return nil }
            let page = (pv.displayMode == .singlePageContinuous)
                ? (pv.page(for: CGPoint(x: pv.bounds.midX, y: pv.bounds.midY), nearest: true) ?? pv.currentPage)
                : pv.currentPage
            guard let page else { return nil }
            let index = doc.index(for: page)
            return index == NSNotFound ? nil : index
        }

        func syncCurrentPageFromViewport(_ pv: PDFView) {
            if (pv as? CustomPDFView)?.isPreservingViewportAnchor == true { return }
            guard let doc = pv.document else { return }

            guard let newIndex = Self.visiblePageIndex(of: pv),
                  let currentPage = doc.page(at: newIndex) else { return }
            let previous = parent.currentPageIndex
            if newIndex != previous {
                // Do not mark an intermediate page as reported. Layout can move
                // again before this block runs, then return to that very page.
                // Only an accepted report may change the next jump comparison.
                DispatchQueue.main.async { [weak self, weak pv, weak doc] in
                    guard let self, let pv, let doc,
                          pv.document === doc, self.parent.document === doc,
                          self.parent.currentPageIndex == previous,
                          (pv as? CustomPDFView)?.isPreservingViewportAnchor != true,
                          Self.visiblePageIndex(of: pv) == newIndex else { return }
                    self.lastRequestedPageIndex = newIndex
                    self.parent.currentPageIndex = newIndex
                }
                // ONLY adapt scale in Single Page mode!
                // In continuous mode, do NOT change scale factor mid-scroll because that causes jumping and horizontal shifting!
                if self.parent.isSmartFitActive && pv.displayMode == .singlePage {
                    (pv as? CustomPDFView)?.applySmartScale(for: currentPage, animated: false)
                }
            }
        }

        func setupNotifications(for pdfView: PDFView) {
            for obs in notificationObservers {
                NotificationCenter.default.removeObserver(obs)
            }
            notificationObservers.removeAll()

            // Observe page changes
            let pageChangeObs = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                guard let self = self, let pv = pdfView else { return }
                self.syncCurrentPageFromViewport(pv)
                (pv as? CustomPDFView)?.overlayView?.viewportDidChange()
                if let custom = pv as? CustomPDFView {
                    custom.noteScrollActivity(scheduleEditPrewarm: custom.isImageEditModeActive)
                }
            }
            notificationObservers.append(pageChangeObs)

            // Observe annotation click hits (only open popover if sticky note or custom note exists)
            let annotationHitObs = NotificationCenter.default.addObserver(
                forName: .PDFViewAnnotationHit,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] notif in
                guard let self = self, let pv = pdfView as? CustomPDFView else { return }
                if let ann = notif.userInfo?["PDFAnnotationHit"] as? PDFAnnotation,
                   let page = ann.page,
                   let doc = pv.document {
                    let pageIndex = doc.index(for: page)
                    let color = StudentHighlightColor.closest(to: ann.color)
                    let typeStr = ann.type ?? ""
                    let noteText = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    
                    // Native Preview behavior: only pop out if this is an explicit note!
                    if typeStr == "Text" || !noteText.isEmpty {
                        let record = StudentAnnotationRecord(
                            id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                            pageIndex: pageIndex,
                            style: (typeStr == "Text") ? .note : .highlight,
                            color: color,
                            selectedText: (typeStr == "Text") ? "" : (page.selection(for: ann.bounds)?.string ?? ""),
                            noteText: noteText,
                            date: ann.modificationDate ?? Date(),
                            rect: ann.bounds,
                            annotation: ann,
                            page: page
                        )
                        self.parent.onAnnotationSelected?(record)
                    }
                }
            }
            notificationObservers.append(annotationHitObs)

            // Observe annotation changes scoped strictly to this view's own PDFDocument.
            let annotationsChangedObs = NotificationCenter.default.addObserver(
                forName: .PDFAnnotationsDidChange,
                object: nil,
                queue: .main
            ) { [weak pdfView] note in
                guard let pdfView, let targetDoc = pdfView.document else { return }
                if let notifPage = note.object as? PDFPage {
                    guard notifPage.document === targetDoc else { return }
                } else if let notifDoc = note.object as? PDFDocument {
                    guard notifDoc === targetDoc else { return }
                } else {
                    guard pdfView.window?.isKeyWindow == true || pdfView.window?.isMainWindow == true else { return }
                }
                (pdfView as? CustomPDFView)?.forceRedrawAnnotations()
            }
            notificationObservers.append(annotationsChangedObs)

            // Observe frame/window resizing (scaling & anchoring are handled atomically in CustomPDFView.setFrameSize)
            pdfView.postsFrameChangedNotifications = true
            let frameChangeObs = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                guard let self = self,
                      let pv = pdfView as? CustomPDFView else { return }
                let currentSize = pv.bounds.size
                guard currentSize.width > 50 && currentSize.height > 50 else { return }
                guard currentSize != self.lastObservedBoundsSize else { return }
                self.lastObservedBoundsSize = currentSize
                pv.overlayView?.viewportDidChange()
            }
            notificationObservers.append(frameChangeObs)

            // Observe scale changes: if user manually zoomed away from smart scale, deactivate smart fit
            let scaleChangeObs = NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                guard let self = self, let pv = pdfView as? CustomPDFView else { return }
                pv.reapplyActiveScaleAnchorIfNeeded()
                pv.overlayView?.repositionInlineTextView()
                pv.overlayView?.syncHardwareDragLayers()
                pv.overlayView?.repaintWithHotspots()
                pv.schedulePostScaleHotspotRefresh()
                
                // If user changed scale away from smart fit scale (not during Smart Fit's own transition),
                // mark smart fit as inactive so custom zoom is preserved.
                if !pv.isApplyingSmartScale, self.parent.isSmartFitActive, let page = pv.anchoredVisiblePage() ?? pv.currentPage {
                    let fitScale = pv.smartScaleFactor(for: page)
                    if abs(pv.scaleFactor - fitScale) > 0.05 {
                        DispatchQueue.main.async {
                            if self.parent.isSmartFitActive {
                                self.parent.isSmartFitActive = false
                            }
                        }
                    }
                }
            }
            notificationObservers.append(scaleChangeObs)

            // Observe visible pages changes
            let visiblePagesObs = NotificationCenter.default.addObserver(
                forName: .PDFViewVisiblePagesChanged,
                object: pdfView,
                queue: .main
            ) { [weak pdfView] _ in
                guard let pv = pdfView as? CustomPDFView else { return }
                pv.overlayView?.viewportDidChange()
                pv.syncVisibleEditedPageBackgrounds()
            }
            notificationObservers.append(visiblePagesObs)

            // Observe internal clip view scrolling & live magnification gestures
            if let scrollView = findScrollView(in: pdfView) {
                scrollView.contentView.postsBoundsChangedNotifications = true
                let scrollObs = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: scrollView.contentView,
                    queue: .main
                ) { [weak self, weak pdfView] _ in
                    guard let pv = pdfView else { return }
                    if pv.displayMode == .singlePageContinuous {
                        self?.syncCurrentPageFromViewport(pv)
                    }
                    if let custom = pv as? CustomPDFView {
                        custom.noteScrollActivity(scheduleEditPrewarm: custom.isImageEditModeActive)
                        custom.overlayView?.repositionInlineTextView()
                        custom.overlayView?.viewportDidChange()
                        custom.refreshClippedHotspotOverlaysIfNeeded()
                    }
                }
                notificationObservers.append(scrollObs)

                let willLiveScrollObs = NotificationCenter.default.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak pdfView] _ in
                    (pdfView as? CustomPDFView)?.setLiveScrolling(true)
                }
                notificationObservers.append(willLiveScrollObs)

                let didEndLiveScrollObs = NotificationCenter.default.addObserver(
                    forName: NSScrollView.didEndLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak pdfView] _ in
                    guard let custom = pdfView as? CustomPDFView else { return }
                    custom.setLiveScrolling(false)
                    custom.refreshClippedHotspotOverlaysIfNeeded()
                }
                notificationObservers.append(didEndLiveScrollObs)

                let willLiveMagnifyObs = NotificationCenter.default.addObserver(
                    forName: NSScrollView.willStartLiveMagnifyNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak pdfView] _ in
                    (pdfView as? CustomPDFView)?.beginLiveMagnify()
                }
                notificationObservers.append(willLiveMagnifyObs)

                let didEndLiveMagnifyObs = NotificationCenter.default.addObserver(
                    forName: NSScrollView.didEndLiveMagnifyNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak pdfView] _ in
                    guard let custom = pdfView as? CustomPDFView else { return }
                    custom.endLiveMagnify()
                    custom.invalidateHotspotOverlays()
                    custom.schedulePostScaleHotspotRefresh()
                }
                notificationObservers.append(didEndLiveMagnifyObs)
            }
        }

        deinit {
            for obs in notificationObservers {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }
}

