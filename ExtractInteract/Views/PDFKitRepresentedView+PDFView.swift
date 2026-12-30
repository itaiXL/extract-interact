import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Specialized PDFView Subclass
public final class CustomPDFView: PDFView, NSUserInterfaceValidations {
    public var isSnipModeActive: Bool = false {
        didSet {
            guard isSnipModeActive != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }

    public var hotspots: [Hotspot] = [] {
        didSet {
            guard hotspots != oldValue else { return }
            preparedHotspotCache.removeAll()
            overlayView?.repaintWithHotspots()
        }
    }

    public var hotspotsByPage: [Int: [Hotspot]] = [:] {
        didSet {
            guard hotspotsByPage != oldValue else { return }
            preparedHotspotCache.removeAll()
            overlayView?.repaintWithHotspots()
        }
    }

    /// A page's hotspots split by kind with near-identical boxes removed. Built once per change of the
    /// hotspot data instead of on every redraw and every mouse move.
    struct PreparedHotspots {
        var images: [Hotspot] = []
        var texts: [Hotspot] = []
    }

    private var preparedHotspotCache: [Int: PreparedHotspots] = [:]

    func preparedHotspots(forPage pageIndex: Int) -> PreparedHotspots {
        if let cached = preparedHotspotCache[pageIndex] {
            return cached
        }
        var prepared = PreparedHotspots()
        for spot in hotspotsForPage(pageIndex) {
            let isDuplicate: (Hotspot) -> Bool = {
                abs($0.x - spot.x) < 0.005 && abs($0.y - spot.y) < 0.005 &&
                abs($0.width - spot.width) < 0.005 && abs($0.height - spot.height) < 0.005
            }
            switch spot.kind {
            case .image:
                // Two complementary clips can have the very same frame.
                if !prepared.images.contains(where: { isDuplicate($0) && $0.imageHitPaths == spot.imageHitPaths }) {
                    prepared.images.append(spot)
                }
            case .text:
                if !prepared.texts.contains(where: isDuplicate) { prepared.texts.append(spot) }
            }
        }
        preparedHotspotCache[pageIndex] = prepared
        return prepared
    }

    public func hotspotsForPage(_ pageIndex: Int) -> [Hotspot] {
        if let spots = hotspotsByPage[pageIndex] {
            return spots
        }
        return hotspots.filter { $0.pageIndex == pageIndex }
    }

    public var isImageHotspotsVisible: Bool = true {
        didSet {
            guard isImageHotspotsVisible != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var isTextHotspotsVisible: Bool = false {
        didSet {
            guard isTextHotspotsVisible != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var isSmartFitActive: Bool = true

    public var searchMatchedHotspotIds: Set<UUID> = [] {
        didSet {
            guard searchMatchedHotspotIds != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var activeSearchHotspotId: UUID? = nil {
        didSet {
            guard activeSearchHotspotId != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }

    private var highlighterMouseMonitor: Any?

    public var isHighlighterActive: Bool = false {
        didSet {
            guard isHighlighterActive != oldValue else { return }
            if isHighlighterActive {
                startHighlighterMonitor()
            } else {
                stopHighlighterMonitor()
            }
            overlayView?.repaintWithHotspots()
        }
    }
    public var activeHighlightColor: StudentHighlightColor = .yellow
    public var activeMarkupStyle: StudentMarkupStyle = .highlight
    public var isAddNoteModeActive: Bool = false {
        didSet {
            guard isAddNoteModeActive != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var isAddTextBoxModeActive: Bool = false {
        didSet {
            guard isAddTextBoxModeActive != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var isImageEditModeActive: Bool = false {
        didSet {
            guard isImageEditModeActive != oldValue else { return }
            if isImageEditModeActive {
                prewarmEditModeVisiblePages()
            } else {
                if overlayView?.inlineTextView != nil {
                    overlayView?.endInlineEditing(commit: true)
                }
                overlayView?.clearImageSelection()
                overlayView?.clearTextLayerSelection()
                overlayView?.cancelPendingImageDragOrResize()
            }
            overlayView?.repaintWithHotspots()
        }
    }
    public var isMultiSelectModeActive: Bool = false {
        didSet {
            guard isMultiSelectModeActive != oldValue else { return }
            overlayView?.repaintWithHotspots()
        }
    }
    public var onAnnotationSelected: ((StudentAnnotationRecord) -> Void)?
    public var onAnnotationAdded: ((StudentAnnotationRecord) -> Void)?
    public var onTextAnnotationSelected: ((StudentAnnotationRecord) -> Void)?
    public var onTextAnnotationDeselected: (() -> Void)?
    public var onToolModeDeactivated: (() -> Void)?
    /// Asked for when the canvas itself leaves Edit Mode (Escape), so the viewer's own flag follows.
    /// Without it the view's flag would be put straight back by the next render.
    public var onEditModeDismissed: (() -> Void)?
    public var onInlineTextEditingChanged: ((Bool) -> Void)?
    public var onMultiSelectHotspotsChanged: (([Hotspot]) -> Void)?
    
    public var activeFontSize: CGFloat = 14.0
    public var activeTextColor: NSColor = .black
    public var activeIsBold: Bool = false
    public var activeIsItalic: Bool = false
    public var activeTextAlignment: NSTextAlignment = .left

    public func selectTextAnnotation(matching id: String, onPage pageIndex: Int? = nil) {
        overlayView?.selectTextAnnotation(matching: id, onPage: pageIndex)
    }

    @discardableResult
    public func updateSelectedTextFormatting(
        textColor: NSColor? = nil,
        fontSize: CGFloat? = nil,
        isBold: Bool? = nil,
        isItalic: Bool? = nil,
        alignment: NSTextAlignment? = nil,
        hasBackground: Bool? = nil,
        backgroundColor: NSColor? = nil
    ) -> Bool {
        overlayView?.updateSelectedTextFormatting(
            textColor: textColor,
            fontSize: fontSize,
            isBold: isBold,
            isItalic: isItalic,
            alignment: alignment,
            hasBackground: hasBackground,
            backgroundColor: backgroundColor
        ) ?? false
    }

    public func deleteSelectedAnnotation() {
        overlayView?.deleteSelectedAnnotation()
    }

    public override func copy(_ sender: Any?) {
        if overlayView?.copyCurrentSelectionOrFigures() == true {
            return
        }
        super.copy(sender)
    }

    @objc public func cut(_ sender: Any?) {
        if overlayView?.cutCurrentSelection() == true {
            return
        }
    }

    @objc public func paste(_ sender: Any?) {
        _ = pasteImageFromPasteboard()
    }

    @discardableResult
    public func duplicateSelectedItem() -> Bool {
        overlayView?.duplicateCurrentSelection() ?? false
    }

    public func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) {
            return NativePDFExtractor.shared.canPasteImage()
        }
        if item.action == #selector(cut(_:)) {
            return overlayView?.selectedImageItemID != nil
                || overlayView?.selectedTextAnnotation != nil
                || overlayView?.selectedTextLayerItemID != nil
        }
        if item.action == #selector(copy(_:)) {
            if overlayView?.selectedImageItemID != nil
                || overlayView?.selectedTextLayerItemID != nil
                || (overlayView?.multiSelectedHotspots.count ?? 0) >= 2 {
                return true
            }
            if let str = currentSelection?.string,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
        if let action = item.action {
            return self.responds(to: action)
        }
        return false
    }

    /// Maps an `NSEvent` key press to a canonical lowercase ASCII shortcut character, falling back
    /// to physical ANSI virtual keyCodes when the active keyboard layout produces non-Latin characters
    /// (e.g. Hebrew, Arabic, Greek, Russian) so shortcuts work consistently across all input sources.
    public static func canonicalShortcutKey(for event: NSEvent) -> String {
        if let raw = event.charactersIgnoringModifiers?.lowercased(), raw.count == 1,
           let scalar = raw.unicodeScalars.first, scalar.isASCII {
            return raw
        }
        return Self.ansiShortcutKey(forKeyCode: event.keyCode) ?? ""
    }

    public static func ansiShortcutKey(forKeyCode keyCode: UInt16) -> String? {
        switch keyCode {
        case 0: return "a"
        case 1: return "s"
        case 2: return "d"
        case 3: return "f"
        case 4: return "h"
        case 5: return "g"
        case 6: return "z"
        case 7: return "x"
        case 8: return "c"
        case 9: return "v"
        case 11: return "b"
        case 12: return "q"
        case 13: return "w"
        case 14: return "e"
        case 15: return "r"
        case 17: return "t"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 24: return "="
        case 27: return "-"
        case 29: return "0"
        case 30: return "]"
        case 31: return "o"
        case 32: return "u"
        case 33: return "["
        case 34: return "i"
        case 35: return "p"
        case 37: return "l"
        case 45: return "n"
        case 46: return "m"
        case 47: return "."
        case 50: return "`"
        default: return nil
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if overlayView?.inlineTextView == nil, !(self.window?.firstResponder is NSTextView) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let relevantFlags = flags.intersection([.command, .control, .option, .shift])
            if relevantFlags == .command {
                switch Self.canonicalShortcutKey(for: event) {
                case "c":
                    if overlayView?.copyCurrentSelectionOrFigures() == true { return true }
                case "x":
                    if overlayView?.cutCurrentSelection() == true { return true }
                case "a":
                    // Select every bit of text on the page the app will actually let you edit.
                    if overlayView?.selectAllEditableTextOnCurrentPage() == true { return true }
                case "v":
                    if pasteImageFromPasteboard() { return true }
                default:
                    break
                }
            } else if relevantFlags == [.command, .option] {
                switch Self.canonicalShortcutKey(for: event) {
                case "]":
                    if overlayView?.bringSelectedFigureForward() == true { return true }
                case "[":
                    if overlayView?.sendSelectedFigureBackward() == true { return true }
                default:
                    break
                }
            } else if relevantFlags == [.command, .option, .shift] {
                switch Self.canonicalShortcutKey(for: event) {
                case "]":
                    if overlayView?.bringSelectedFigureToFront() == true { return true }
                case "[":
                    if overlayView?.sendSelectedFigureToBack() == true { return true }
                default:
                    break
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func startHighlighterMonitor() {
        stopHighlighterMonitor()
        highlighterMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            // Only a mouse-up inside this view ends a highlighter drag. A click on the toolbar, in
            // the sidebar or in another window must not turn the current selection into a highlight.
            guard let self = self, self.isHighlighterActive, event.window === self.window else { return event }
            guard self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            DispatchQueue.main.async { [weak self] in
                self?.handleHighlighterSelectionRelease()
            }
            return event
        }
    }

    private func stopHighlighterMonitor() {
        if let monitor = highlighterMouseMonitor {
            NSEvent.removeMonitor(monitor)
            highlighterMouseMonitor = nil
        }
    }

    public func handleHighlighterSelectionRelease() {
        guard isHighlighterActive,
              let sel = currentSelection,
              let str = sel.string,
              let doc = document else { return }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prevent accidental 1-character/space clicks from creating stray highlight dots
        guard trimmed.count >= 2 else { return }
        
        let targetPage = sel.pages.first ?? currentPage
        guard let page = targetPage else { return }
        let bounds = sel.bounds(for: page)
        // Ensure selection has a minimum width and height to prevent single-pixel micro-drags
        guard bounds.width >= 5.0 && bounds.height >= 5.0 else { return }
        
        let pageIndex = doc.index(for: page)

        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: activeHighlightColor,
            style: activeMarkupStyle,
            undoManager: self.window?.undoManager
        ) {
            clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: activeMarkupStyle,
                color: activeHighlightColor,
                selectedText: trimmed,
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            onAnnotationAdded?(record)
            forceRedrawAnnotations()
        }
    }

    public func forceRedrawAnnotations() {
        self.setNeedsDisplay(self.bounds)
        self.needsDisplay = true
        if let docView = self.documentView {
            let visibleRect = docView.visibleRect
            for sub in docView.subviews where visibleRect.intersects(sub.frame) {
                sub.setNeedsDisplay(sub.bounds)
                sub.needsDisplay = true
            }
        }
        self.overlayView?.repaintWithHotspots()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopHighlighterMonitor()
        } else if isHighlighterActive {
            startHighlighterMonitor()
        }
    }

    deinit {
        stopHighlighterMonitor()
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    public override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        // Note: Highlighter selection release is monitored asynchronously via startHighlighterMonitor()
        // Removing the synchronous duplicate call here prevents double-firing.
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let locInView = self.convert(event.locationInWindow, from: nil)
            if let page = self.page(for: locInView, nearest: false),
               let doc = self.document {
                let pagePoint = self.convert(locInView, to: page)
                if let ann = page.annotation(at: pagePoint), ann.shouldDisplay {
                    let pageIndex = doc.index(for: page)
                    let color = StudentHighlightColor.closest(to: ann.color)
                    let typeStr = ann.type ?? ""
                    let style: StudentMarkupStyle
                    switch typeStr {
                    case "Text": style = .note
                    case "FreeText": style = .freeText
                    case "Underline": style = .underline
                    case "StrikeOut": style = .strikeOut
                    default: style = .highlight
                    }
                    let rawContents = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let quoteText = (style == .note || style == .freeText) ? "" : (page.selection(for: ann.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawContents)
                    let noteText = (rawContents == quoteText) ? "" : rawContents
                    
                    // Only intercept double-click if it is a sticky note, text box, or has a student note!
                    // Highlights without notes allow native double-click word selection (or in-place text edit in Edit Mode).
                    if style == .note || style == .freeText || !noteText.isEmpty {
                        let record = StudentAnnotationRecord(
                            id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                            pageIndex: pageIndex,
                            style: style,
                            color: color,
                            selectedText: quoteText,
                            noteText: noteText,
                            date: ann.modificationDate ?? Date(),
                            rect: ann.bounds,
                            annotation: ann,
                            page: page
                        )
                        self.onAnnotationSelected?(record)
                        return
                    }
                }
                if isImageEditModeActive,
                   let overlay = overlayView,
                   overlay.inlineTextView == nil {
                    let locInOverlay = overlay.convert(event.locationInWindow, from: nil)
                    let store = PDFImageLayerStore.store(for: doc)
                    if let existingTextItem = store?.textItem(at: pagePoint, on: page) {
                        self.clearSelection()
                        overlay.startInlineEditing(forTextLayerItem: existingTextItem, on: page, clickPointInOverlay: locInOverlay)
                        return
                    }
                    if store?.hasConsumedOriginalText(at: pagePoint, on: page) != true,
                       let healedLine = Self.healedVisualLineSelection(at: pagePoint, on: page) {
                        self.clearSelection()
                        overlay.beginInPlaceEditingOfPDFText(
                            rect: healedLine.rect,
                            text: healedLine.text,
                            on: page,
                            clickPointInOverlay: locInOverlay,
                            selection: healedLine.selection
                        )
                        return
                    }
                }
            }
        }
        forwardMouseDownWithoutSpuriousAutoscroll(event)
    }

    /// Hands the press to PDFKit, then undoes any scrolling a press that never moved caused.
    ///
    /// PDFKit answers a press by running its own text-selection tracking loop, and on the way in
    /// that loop calls `-[NSClipView autoscroll:]`:
    ///
    ///     -[NSClipView autoscroll:]
    ///     -[PDFViewController trackStandardTextSelection:]
    ///     -[PDFViewController mouseDown:]
    ///
    /// Autoscroll is meant for a drag that has left the viewport, and in this view it fires for a
    /// press in the middle of the page as well, nudging the document a fixed step towards its
    /// start. Every click moved the page out from under the pointer, so a line clicked was not the
    /// line edited, and the press that opened an editor scrolled it away again.
    ///
    /// Rather than guess at PDFKit's internals, this holds it to the rule a press obeys everywhere:
    /// a click that does not move the pointer does not scroll the document. A press that really is
    /// a drag — the tracking loop only returns on mouse-up, so by then the pointer has moved —
    /// keeps whatever scrolling it earned, autoscroll at the edges included.
    private func forwardMouseDownWithoutSpuriousAutoscroll(_ event: NSEvent) {
        guard let clipView = findScrollView(in: self)?.contentView else {
            super.mouseDown(with: event)
            return
        }
        let downInView = self.convert(event.locationInWindow, from: nil)
        let linkAnn: PDFAnnotation? = {
            guard let p = self.page(for: downInView, nearest: false) else { return nil }
            let pt = self.convert(downInView, to: p)
            return p.annotations.first {
                ($0.type == "Link" || $0.destination != nil || $0.url != nil || $0.action != nil)
                    && $0.bounds.contains(pt)
            }
        }()
        if event.clickCount == 1,
           !event.modifierFlags.contains(.option),
           let linkAnn,
           let dest = (linkAnn.action as? PDFActionGoTo)?.destination ?? linkAnn.destination {
            if dest.point.x == kPDFDestinationUnspecifiedValue && dest.point.y == kPDFDestinationUnspecifiedValue,
               let targetPage = dest.page {
                self.go(to: targetPage)
            } else {
                self.go(to: dest)
            }
            return
        }
        let pageBefore = self.currentPage
        let originBefore = clipView.bounds.origin
        let downLocation = NSEvent.mouseLocation

        super.mouseDown(with: event)

        if let linkAnn, self.currentPage === pageBefore {
            if let goTo = linkAnn.action as? PDFActionGoTo {
                self.go(to: goTo.destination)
                return
            } else if let dest = linkAnn.destination {
                self.go(to: dest)
                return
            }
        }

        // Never undo scroll after clicking a PDF link or changing pages.
        if linkAnn != nil || self.currentPage !== pageBefore {
            return
        }

        let movedBy = hypot(NSEvent.mouseLocation.x - downLocation.x,
                            NSEvent.mouseLocation.y - downLocation.y)
        let scrolledBy = hypot(clipView.bounds.origin.x - originBefore.x,
                               clipView.bounds.origin.y - originBefore.y)
        guard scrolledBy > 0.5 else { return }

        let endInView: NSPoint = {
            if let win = self.window {
                return self.convert(win.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            }
            return downInView
        }()
        let safeInterior = bounds.insetBy(dx: 16.0, dy: 16.0)
        let stayedInsideInterior = safeInterior.contains(downInView) && safeInterior.contains(endInView)

        if movedBy <= 3.0 || (stayedInsideInterior && scrolledBy <= 80.0) {
            clipView.scroll(to: originBefore)
            (clipView.superview as? NSScrollView)?.reflectScrolledClipView(clipView)
        }
    }

    /// Reconstructs the complete visual line at `pagePoint` by healing PDFKit's mid-word line splits
    /// (e.g. `"1. O"` + `"bstetrical"` or `"speculu"` + `"m introdu"` + `"ced..."` in Skia/Type3 PDFs)
    /// while respecting wide column gutters so multi-column tables stay per-cell.
    static func healedVisualLineSelection(
        at pagePoint: CGPoint,
        on page: PDFPage
    ) -> (selection: PDFSelection, rect: CGRect, text: String)? {
        let healedLines = NativePDFExtractor.healedVisualLines(for: page)
        let matching = healedLines.filter { $0.pageRect.insetBy(dx: -3.0, dy: -2.0).contains(pagePoint) }
        if let best = matching.min(by: { a, b in
            let da = abs(a.pageRect.midY - pagePoint.y)
            let db = abs(b.pageRect.midY - pagePoint.y)
            if abs(da - db) > 1.0 { return da < db }
            return a.pageRect.width < b.pageRect.width
        }), !best.segments.isEmpty {
            var combined: PDFSelection? = nil
            for seg in best.segments {
                if let existing = combined {
                    existing.add(seg.selection)
                } else if let copy = seg.selection.copy() as? PDFSelection {
                    combined = copy
                } else {
                    combined = seg.selection
                }
            }
            if let combined, !best.pageRect.isEmpty {
                return (combined, best.pageRect, best.text)
            }
        }
        if let lineSel = page.selectionForLine(at: pagePoint),
           let lineText = lineSel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lineText.isEmpty {
            let lineRect = lineSel.bounds(for: page)
            if !lineRect.isEmpty {
                return (lineSel, lineRect, lineText)
            }
        }
        return nil
    }

    // MARK: - Smart Adaptive Scaling ("Glide Through") & Viewport Anchoring

    struct ViewportAnchor {
        let page: PDFPage
        let pageIndex: Int
        let pagePoint: CGPoint
        let viewportFraction: CGPoint
    }

    private var viewportAnchorDepth: Int = 0
    // Count synchronous changes only. A delayed completion must never decrement
    // the guard belonging to a different gesture or a replacement document.
    var isPreservingViewportAnchor: Bool {
        viewportAnchorDepth > 0 || liveResizeAnchor != nil || liveMagnifyAnchor != nil || animatedScale?.anchor != nil
    }
    private var liveResizeAnchor: ViewportAnchor? = nil
    private var liveMagnifyAnchor: ViewportAnchor? = nil
    private var animatedScale: (id: UUID, anchor: ViewportAnchor?)?
    private var postResizeAnchorWorkItem: DispatchWorkItem? = nil

    func anchoredVisiblePage() -> PDFPage? {
        (displayMode == .singlePageContinuous)
            ? (page(for: CGPoint(x: bounds.midX, y: bounds.midY), nearest: true) ?? currentPage)
            : currentPage
    }

    func captureViewportAnchor(atViewPoint viewPoint: CGPoint? = nil) -> ViewportAnchor? {
        guard let doc = document, bounds.width > 20, bounds.height > 20 else { return nil }
        var anchorPt = viewPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
        anchorPt.x = min(max(bounds.minX, anchorPt.x), bounds.maxX)
        anchorPt.y = min(max(bounds.minY, anchorPt.y), bounds.maxY)
        let fraction = CGPoint(
            x: (anchorPt.x - bounds.minX) / bounds.width,
            y: (anchorPt.y - bounds.minY) / bounds.height
        )
        let targetPage: PDFPage? = (displayMode == .singlePageContinuous)
            ? (page(for: anchorPt, nearest: false) ?? page(for: anchorPt, nearest: true) ?? currentPage)
            : currentPage
        guard let targetPage else { return nil }
        let pageIndex = doc.index(for: targetPage)
        guard pageIndex != NSNotFound else { return nil }

        var pagePt = convert(anchorPt, to: targetPage)
        if self.page(for: anchorPt, nearest: false) == nil {
            let pageBounds = targetPage.bounds(for: displayBox)
            if !pageBounds.isNull && !pageBounds.isEmpty {
                pagePt.x = min(max(pageBounds.minX, pagePt.x), pageBounds.maxX)
                pagePt.y = min(max(pageBounds.minY, pagePt.y), pageBounds.maxY)
            }
        }
        return ViewportAnchor(page: targetPage, pageIndex: pageIndex, pagePoint: pagePt, viewportFraction: fraction)
    }

    func restoreViewportAnchor(_ anchor: ViewportAnchor) {
        guard let doc = document,
              doc.index(for: anchor.page) != NSNotFound,
              bounds.width > 20, bounds.height > 20 else { return }

        if displayMode == .singlePage && currentPage !== anchor.page {
            super.go(to: anchor.page)
        }
        centerHorizontally()

        guard let scrollView = findScrollView(in: self) else { return }
        let clipView = scrollView.contentView
        guard clipView.documentView != nil else { return }

        let posInSelf = convert(anchor.pagePoint, from: anchor.page)
        let desiredInSelf = CGPoint(
            x: bounds.minX + bounds.width * anchor.viewportFraction.x,
            y: bounds.minY + bounds.height * anchor.viewportFraction.y
        )
        let posInClip = clipView.convert(posInSelf, from: self)
        let desiredInClip = clipView.convert(desiredInSelf, from: self)
        let dx = posInClip.x - desiredInClip.x
        let dy = posInClip.y - desiredInClip.y

        let docRect = clipView.documentRect
        var newOrigin = clipView.bounds.origin
        if docRect.width > clipView.bounds.width + 0.5 {
            let minX = docRect.minX
            let maxX = max(minX, docRect.maxX - clipView.bounds.width)
            newOrigin.x = min(max(minX, newOrigin.x + dx), maxX)
        }
        if docRect.height > clipView.bounds.height + 0.5 {
            let minY = docRect.minY
            let maxY = max(minY, docRect.maxY - clipView.bounds.height)
            newOrigin.y = min(max(minY, newOrigin.y + dy), maxY)
        }

        if abs(newOrigin.x - clipView.bounds.origin.x) > 0.25 || abs(newOrigin.y - clipView.bounds.origin.y) > 0.25 {
            clipView.scroll(to: newOrigin)
            scrollView.reflectScrolledClipView(clipView)
        }
        centerHorizontally()
    }

    func performAnchoredViewportChange(anchor explicitAnchor: ViewportAnchor? = nil, _ mutate: () -> Void) {
        let anchor = explicitAnchor ?? liveResizeAnchor ?? liveMagnifyAnchor ?? captureViewportAnchor()
        viewportAnchorDepth += 1
        defer {
            viewportAnchorDepth = max(0, viewportAnchorDepth - 1)
            // The restored position can be the last scroll event PDFKit
            // sends. Reconcile only after the outermost refit has finished.
            if !isPreservingViewportAnchor, displayMode == .singlePageContinuous, let explicitAnchor,
               anchoredVisiblePage() === explicitAnchor.page {
                viewerCoordinator?.syncCurrentPageFromViewport(self)
                scheduleBackgroundCheck()
            }
        }
        mutate()
        if let anchor {
            restoreViewportAnchor(anchor)
        }
    }

    func setDisplayModeAnchored(_ targetMode: PDFDisplayMode, smartFit: Bool) {
        performAnchoredViewportChange {
            if displayMode != targetMode {
                displayMode = targetMode
            }
            if smartFit, let pg = anchoredVisiblePage() ?? currentPage {
                let targetScale = smartScaleFactor(for: pg)
                if autoScales { autoScales = false }
                if abs(scaleFactor - targetScale) > 0.02 {
                    isApplyingSmartScale = true
                    scaleFactor = targetScale
                    isApplyingSmartScale = false
                }
            }
            centerHorizontally()
        }
    }

    func reapplyActiveScaleAnchorIfNeeded() {
        guard let anchor = liveMagnifyAnchor ?? animatedScale?.anchor ?? liveResizeAnchor else { return }
        viewportAnchorDepth += 1
        defer { viewportAnchorDepth = max(0, viewportAnchorDepth - 1) }
        restoreViewportAnchor(anchor)
    }

    private func cancelAnimatedScale() {
        guard animatedScale != nil else { return }
        animatedScale = nil
        isApplyingSmartScale = false
    }

    // A new navigation request owns the viewport even if the old pinch or
    // resize hasn't sent its end event yet. Discard its position without restoring it.
    private func interruptViewportRestoration() {
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        liveResizeAnchor = nil
        liveMagnifyAnchor = nil
        cancelAnimatedScale()
    }

    func beginLiveMagnify(atViewPoint viewPoint: CGPoint? = nil) {
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        cancelAnimatedScale()
        if liveMagnifyAnchor == nil, let captured = captureViewportAnchor(atViewPoint: viewPoint) {
            liveMagnifyAnchor = captured
        }
    }

    func endLiveMagnify() {
        guard let anchor = liveMagnifyAnchor else { return }
        restoreViewportAnchor(anchor)
        liveMagnifyAnchor = nil
        overlayView?.viewportDidChange()
    }

    private func schedulePostResizeAnchorRestore(_ anchor: ViewportAnchor) {
        postResizeAnchorWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.postResizeAnchorWorkItem = nil
            guard !self.isInLiveScrollGesture, !self.isActivelyScrolling, !self.inLiveResize else { return }
            self.viewportAnchorDepth += 1
            defer { self.viewportAnchorDepth = max(0, self.viewportAnchorDepth - 1) }
            self.restoreViewportAnchor(anchor)
            self.overlayView?.viewportDidChange()
        }
        postResizeAnchorWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    public override func zoomIn(_ sender: Any?) {
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        cancelAnimatedScale()
        performAnchoredViewportChange {
            super.zoomIn(sender)
        }
    }

    public override func zoomOut(_ sender: Any?) {
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        cancelAnimatedScale()
        performAnchoredViewportChange {
            super.zoomOut(sender)
        }
    }

    public override func magnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let anchorPt = (bounds.contains(pt) && page(for: pt, nearest: false) != nil) ? pt : nil
        if event.phase == .began {
            beginLiveMagnify(atViewPoint: anchorPt)
        }
        super.magnify(with: event)
        if liveMagnifyAnchor != nil {
            reapplyActiveScaleAnchorIfNeeded()
        }
        if event.phase == .ended || event.phase == .cancelled {
            endLiveMagnify()
        }
    }

    public override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        if liveResizeAnchor == nil, let captured = captureViewportAnchor() {
            liveResizeAnchor = captured
        }
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        guard let anchor = liveResizeAnchor else { return }
        if isSmartFitActive {
            let targetScale = smartScaleFactor(for: anchor.page)
            if autoScales { autoScales = false }
            if abs(scaleFactor - targetScale) > 0.02 {
                isApplyingSmartScale = true
                scaleFactor = targetScale
                isApplyingSmartScale = false
            }
        }
        restoreViewportAnchor(anchor)
        liveResizeAnchor = nil
        overlayView?.viewportDidChange()
        invalidateHotspotOverlays()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = abs(newSize.width - frame.size.width) > 0.5 || abs(newSize.height - frame.size.height) > 0.5
        guard sizeChanged, document != nil, frame.size.width > 50, frame.size.height > 50 else {
            super.setFrameSize(newSize)
            return
        }
        let anchor = liveResizeAnchor ?? captureViewportAnchor()
        viewportAnchorDepth += 1
        defer { viewportAnchorDepth = max(0, viewportAnchorDepth - 1) }

        super.setFrameSize(newSize)

        if let anchor, bounds.width > 50, bounds.height > 50 {
            if isSmartFitActive {
                let targetScale = smartScaleFactor(for: anchor.page)
                if autoScales { autoScales = false }
                if abs(scaleFactor - targetScale) > 0.02 {
                    isApplyingSmartScale = true
                    scaleFactor = targetScale
                    isApplyingSmartScale = false
                }
            }
            restoreViewportAnchor(anchor)
            if !inLiveResize {
                schedulePostResizeAnchorRestore(anchor)
            }
        }
    }

    public override func go(to page: PDFPage) {
        interruptViewportRestoration()
        super.go(to: page)
    }

    public override func go(to destination: PDFDestination) {
        interruptViewportRestoration()
        super.go(to: destination)
    }

    public override func go(to selection: PDFSelection) {
        interruptViewportRestoration()
        super.go(to: selection)
    }
    
    /// Computes the optimal reading scale factor for a given page.
    /// Standard landscape slides fit the window (both width and height).
    /// Tall, A4, or ultra-long continuous pages fit to width so they are never crushed into a microscopic strip.
    public func smartScaleFactor(for page: PDFPage) -> CGFloat {
        guard bounds.width > 50 && bounds.height > 50 else { return 1.0 }
        let pageBounds = page.bounds(for: displayBox).applying(page.transform(for: displayBox)).standardized
        guard pageBounds.width.isFinite, pageBounds.height.isFinite,
              pageBounds.width > 0 && pageBounds.height > 0 else { return 1.0 }
        
        let availableWidth = max(50.0, bounds.width - (displayMode == .singlePageContinuous ? 48.0 : 24.0))
        let availableHeight = max(50.0, bounds.height - 24.0)
        let aspect = pageBounds.height / pageBounds.width
        
        if displayMode == .singlePageContinuous {
            // In Continuous Scroll Mode:
            // Fit to available window width so text is Retina-sharp and fills the reading area
            // without being thrown to the side or leaving lop-sided voids.
            let widthScale = availableWidth / pageBounds.width
            return min(max(widthScale, 0.2), 3.5)
        } else {
            // In Single Page Mode:
            let widthScale = availableWidth / pageBounds.width
            let heightScale = availableHeight / pageBounds.height
            if aspect > 1.25 || pageBounds.height > 1000.0 {
                // Tall or ultra-long page (e.g. A4 handouts, continuous roll note, syllabus):
                // Fit to width so text is Retina-sharp and full reading size.
                return min(max(widthScale, 0.2), 3.5)
            } else {
                // Standard landscape presentation slide:
                // Fit both width and height so entire slide is visible without vertical scroll
                let fitBoth = min(widthScale, heightScale)
                return min(max(fitBoth, 0.2), 3.5)
            }
        }
    }
    
    public func insertTextBoxAtCenter() {
        setupOverlayIfNeeded()
        overlayView?.insertTextBoxAtCenter()
    }
    
    /// Set while `applySmartScale` is updating `scaleFactor` (including animated `⌘0`) so `.PDFViewScaleChanged`
    /// never mistakes a Smart Fit transition for a manual zoom.
    public private(set) var isApplyingSmartScale: Bool = false

    /// Continuous mode uses the widest page as its document width. A plain scale change
    /// after a jump can leave the new, narrower sheet entirely outside the clip. Center
    /// the requested sheet and retain its visible top line even across large scale changes.
    private func continuousFitAnchor(for page: PDFPage, preserving reading: ViewportAnchor?) -> ViewportAnchor? {
        guard displayMode == .singlePageContinuous, let document, page.document === document,
              bounds.width > 50, bounds.height > 50 else { return reading }
        let frame = convert(page.bounds(for: displayBox), from: page).standardized
        guard !frame.isEmpty, frame.midX.isFinite, frame.maxY.isFinite else { return reading }
        let index = document.index(for: page)
        guard index != NSNotFound else { return reading }
        let lineY: CGFloat
        let fractionY: CGFloat
        if let reading, reading.page === page {
            lineY = convert(reading.pagePoint, from: page).y
            fractionY = reading.viewportFraction.y
        } else if frame.minY < bounds.maxY && frame.maxY > bounds.minY {
            lineY = min(frame.maxY, bounds.maxY)
            fractionY = (lineY - bounds.minY) / bounds.height
        } else {
            lineY = frame.maxY
            fractionY = 1
        }
        let point = convert(CGPoint(x: frame.midX, y: lineY), to: page)
        guard point.x.isFinite, point.y.isFinite else { return reading }
        return ViewportAnchor(page: page, pageIndex: index, pagePoint: point,
                              viewportFraction: CGPoint(x: 0.5, y: fractionY))
    }

    private func animateScale(to scale: CGFloat, anchor: ViewportAnchor?) {
        let id = UUID()
        animatedScale = (id, anchor)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().scaleFactor = scale
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, let request = self.animatedScale, request.id == id else { return }
                if let anchor = request.anchor {
                    self.restoreViewportAnchor(anchor)
                } else {
                    self.centerHorizontally()
                }
                self.cancelAnimatedScale()
            }
        })
    }

    /// Applies smart adaptive scaling to the current page.
    public func applySmartScale(for page: PDFPage? = nil, animated: Bool = false) {
        cancelAnimatedScale()
        let reading = page == nil ? (liveResizeAnchor ?? liveMagnifyAnchor ?? captureViewportAnchor()) : nil
        guard let targetPage = page ?? reading?.page ?? anchoredVisiblePage() ?? currentPage else { return }
        guard bounds.width > 50, bounds.height > 50 else {
            if let page { pendingInitialPage = page }
            return
        }
        let anchor = continuousFitAnchor(for: targetPage, preserving: reading)
        let shouldAnchor = page == nil || anchor != nil
        let targetScale = smartScaleFactor(for: targetPage)
        
        // Disable autoScales so PDFKit does not crush tall pages to 0.05x
        if autoScales {
            autoScales = false
        }
        
        if abs(scaleFactor - targetScale) > 0.02 {
            isApplyingSmartScale = true
            if animated {
                animateScale(to: targetScale, anchor: anchor)
                return
            } else if shouldAnchor {
                performAnchoredViewportChange(anchor: anchor) {
                    scaleFactor = targetScale
                }
                isApplyingSmartScale = false
                return
            } else {
                scaleFactor = targetScale
                isApplyingSmartScale = false
            }
        }
        
        if shouldAnchor, let anchor {
            performAnchoredViewportChange(anchor: anchor) {}
        } else {
            centerHorizontally()
        }
    }
    
    /// Forces page width to fill window width (edge-to-edge glide mode)
    public func fitToWidth(for page: PDFPage? = nil, animated: Bool = false) {
        cancelAnimatedScale()
        let reading = page == nil ? (liveResizeAnchor ?? liveMagnifyAnchor ?? captureViewportAnchor()) : nil
        guard let targetPage = page ?? reading?.page ?? anchoredVisiblePage() ?? currentPage else { return }
        guard bounds.width > 50, bounds.height > 50 else {
            if let page { pendingInitialPage = page }
            return
        }
        let anchor = continuousFitAnchor(for: targetPage, preserving: reading)
        let shouldAnchor = page == nil || anchor != nil
        let pageBounds = targetPage.bounds(for: displayBox).applying(targetPage.transform(for: displayBox)).standardized
        guard pageBounds.width.isFinite, pageBounds.width > 0 else { return }
        let availableWidth = max(50.0, bounds.width - (displayMode == .singlePageContinuous ? 48.0 : 24.0))
        let targetScale = min(max(availableWidth / pageBounds.width, 0.2), 3.5)
        
        if autoScales {
            autoScales = false
        }
        
        if abs(scaleFactor - targetScale) > 0.02 {
            if animated {
                animateScale(to: targetScale, anchor: anchor)
                return
            } else if shouldAnchor {
                performAnchoredViewportChange(anchor: anchor) {
                    scaleFactor = targetScale
                }
                return
            } else {
                scaleFactor = targetScale
            }
        }
        
        if shouldAnchor, let anchor {
            performAnchoredViewportChange(anchor: anchor) {}
        } else {
            centerHorizontally()
        }
    }

    // MARK: - Horizontal Centering & Scroll Control
    
    public func findScrollView(in view: NSView? = nil) -> NSScrollView? {
        let root = view ?? self
        if let sv = root as? NSScrollView { return sv }
        for sub in root.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }
    
    public func centerHorizontally() {
        guard let scrollView = findScrollView(in: self) else { return }
        let clipView = scrollView.contentView
        guard let doc = clipView.documentView else { return }
        
        let docWidth = doc.frame.width
        let clipWidth = clipView.bounds.width
        guard clipWidth > 0 else { return }
        
        if docWidth < clipWidth {
            // When document is narrower than the clip view, center the documentView directly
            let extra = floor((clipWidth - docWidth) / 2.0)
            if doc.frame.origin.x != extra {
                doc.frame.origin.x = extra
            }
        } else {
            // When zoomed wider than the clip view, NEVER snap the user's horizontal scroll back to center;
            // only normalize origin.x = 0 and clamp out-of-range scroll offsets cleanly.
            if doc.frame.origin.x != 0 {
                doc.frame.origin.x = 0
            }
            var origin = clipView.bounds.origin
            let maxScrollX = max(0, docWidth - clipWidth)
            let clampedX = min(max(0, origin.x), maxScrollX)
            if abs(origin.x - clampedX) > 0.5 {
                origin.x = clampedX
                clipView.scroll(to: origin)
            }
        }
    }


    public var onSnipCopied: ((String) -> Void)?
    public var onCustomToast: ((String) -> Void)?
    public var onStitchCopied: ((Int) -> Void)?
    public var onHotspotClicked: ((Hotspot) -> Void)?
    public var onHotspotOCRRequested: ((Hotspot) -> Void)?
    public var onPDFDropped: ((URL) -> Void)?

    /// Things the viewer does with a figure beyond copying it. Set by the viewer once the view exists.
    enum FigureCommand {
        case addToShelf, quickLook
    }
    var onFigureCommand: ((FigureCommand, Hotspot, PDFPage) -> Void)?
    var onPrewarmVisiblePages: (([Int], Hotspot?) -> Void)?

    internal private(set) var isActivelyScrolling: Bool = false
    private var isInLiveScrollGesture: Bool = false
    private var scrollSettleWorkItem: DispatchWorkItem?
    private var prewarmDebounceWorkItem: DispatchWorkItem?
    private var postScaleInvalidateWorkItem: DispatchWorkItem?

    /// Tracks active scroll/page transitions so background pre-warming yields CPU/I/O to `PDFTilePool`
    /// while scrolling rapidly through large documents, firing once scrolling settles (~140 ms).
    func setLiveScrolling(_ active: Bool) {
        isInLiveScrollGesture = active
        if active {
            cancelPreviewRecovery()
            isActivelyScrolling = true
            interruptViewportRestoration()
            scrollSettleWorkItem?.cancel()
            prewarmDebounceWorkItem?.cancel()
        } else {
            noteScrollActivity(scheduleEditPrewarm: isImageEditModeActive)
        }
    }

    func noteScrollActivity(scheduleEditPrewarm: Bool) {
        cancelPreviewRecovery()
        isActivelyScrolling = true
        postResizeAnchorWorkItem?.cancel()
        postResizeAnchorWorkItem = nil
        scrollSettleWorkItem?.cancel()
        let settleWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if !self.isInLiveScrollGesture {
                self.isActivelyScrolling = false
                if self.displayMode == .singlePageContinuous {
                    self.viewerCoordinator?.syncCurrentPageFromViewport(self)
                }
                self.scheduleBackgroundCheck()
            }
        }
        scrollSettleWorkItem = settleWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: settleWork)

        if scheduleEditPrewarm {
            schedulePrewarmEditModeVisiblePages(delay: 0.14)
        }
    }

    /// Debounced wrapper for `prewarmEditModeVisiblePages()` used during continuous/rapid scroll.
    func schedulePrewarmEditModeVisiblePages(delay: TimeInterval = 0.14) {
        prewarmDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isImageEditModeActive else { return }
            if self.isInLiveScrollGesture || self.isActivelyScrolling {
                self.schedulePrewarmEditModeVisiblePages(delay: 0.08)
                return
            }
            self.prewarmEditModeVisiblePages()
        }
        prewarmDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Triggers off-main pre-warming of PDF structure/baselines and visible figure bitmaps immediately.
    func prewarmEditModeVisiblePages(priorityHotspot: Hotspot? = nil) {
        prewarmDebounceWorkItem?.cancel()
        prewarmDebounceWorkItem = nil
        guard let doc = document else { return }
        var pageIndices: [Int] = []
        for page in visiblePages {
            let idx = doc.index(for: page)
            if idx != NSNotFound && !pageIndices.contains(idx) {
                pageIndices.append(idx)
            }
        }
        if let firstIdx = pageIndices.first, firstIdx + 1 < doc.pageCount, !pageIndices.contains(firstIdx + 1) {
            pageIndices.append(firstIdx + 1)
        }
        if let p = priorityHotspot, !pageIndices.contains(p.pageIndex), p.pageIndex >= 0, p.pageIndex < doc.pageCount {
            pageIndices.insert(p.pageIndex, at: 0)
        }
        guard !pageIndices.isEmpty else { return }
        PDFImageLayerStore.store(for: doc)?.prewarmStructureAndBaselines(forPages: pageIndices)
        onPrewarmVisiblePages?(pageIndices, priorityHotspot)
    }

    func prewarmHoveredFigure(_ hotspot: Hotspot, on page: PDFPage) {
        guard hotspot.kind == .image, let doc = document else { return }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return }
        prewarmDebounceWorkItem?.cancel()
        prewarmDebounceWorkItem = nil
        PDFImageLayerStore.store(for: doc)?.prewarmStructureAndBaselines(forPages: [pageIndex])
        let needsCrop = hotspot.isVectorGraphic
        if !NativePDFExtractor.shared.hasCachedImage(for: hotspot, on: page, forceRetinaCrop: needsCrop) {
            onPrewarmVisiblePages?([pageIndex], hotspot)
        }
    }

    internal var hoveredHotspot: Hotspot?
    internal var copiedHotspotId: UUID?
    internal var snipStartPoint: NSPoint?
    internal var currentSnipRect: NSRect?

    internal var overlayView: PDFOverlayView?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")])
        pageOverlayViewProvider = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")])
        pageOverlayViewProvider = self
    }

    /// The hotspot overlay PDFKit is currently showing for each page.
    /// Every page overlay PDFKit currently keeps alive. Held weakly and never removed by hand: PDFKit
    /// may ask for a page's new overlay before it retires the old one, so removing "the overlay of
    /// page N" at retirement would drop the new one and leave that page's boxes permanently stale.
    fileprivate let pageHotspotOverlays = NSHashTable<HotspotPageOverlayView>.weakObjects()

    /// The page overlays that currently exist, in no particular order.
    var liveHotspotOverlays: [HotspotPageOverlayView] {
        pageHotspotOverlays.allObjects
    }

    /// Repaints the hotspot boxes on the pages that are on screen, reconciling bounds against each
    /// parent `PDFPageView` so zoomed/magnified overlays never retain stale partial clip regions.
    func invalidateHotspotOverlays() {
        for overlay in liveHotspotOverlays {
            overlay.invalidateFullOverlay()
        }
    }

    /// Re-invalidates any visible page overlay whose currently exposed `visibleRect` grew outside the
    /// backing region painted on its last draw (e.g. panning into a figure after a pinch-zoom).
    func refreshClippedHotspotOverlaysIfNeeded() {
        guard isImageHotspotsVisible || isTextHotspotsVisible ||
              !searchMatchedHotspotIds.isEmpty || !(overlayView?.multiSelectedHotspots.isEmpty ?? true) else {
            return
        }
        for overlay in liveHotspotOverlays where overlay.window != nil && !overlay.isHiddenOrHasHiddenAncestor {
            if overlay.needsRedrawForExposedViewport() {
                overlay.invalidateFullOverlay()
            }
        }
    }

    /// Coalesces one post-zoom invalidation pass after `NSScrollView` magnification settles.
    func schedulePostScaleHotspotRefresh() {
        postScaleInvalidateWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.invalidateHotspotOverlays()
        }
        postScaleInvalidateWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    /// Observes `PDFPageLayer` tile completion and per-quadrant `NativePDFPage` render coverage so a
    /// pinned drag sprite clears in the exact main-thread `CATransaction` when ALL visible covering
    /// tiles finish drawing the committed `targetToken`.
    private final class TileSwapObserver: NSObject {
        private weak var pdfView: CustomPDFView?
        private weak var observedPageLayer: CALayer?
        nonisolated(unsafe) private weak var observedTilesLayer: CALayer?
        nonisolated(unsafe) private var isObserving = false
        nonisolated(unsafe) private var pollTimer: DispatchSourceTimer?
        private weak var page: PDFPage?
        private var dirtyPageRect: CGRect?
        private let targetToken: Int
        private var targetGeneration: Int?
        private var completions: [() -> Void] = []
        private var timeoutWorkItem: DispatchWorkItem?
        private let createdAt = Date()
        private var lastRecoveryAt = Date.distantPast
        private var recoveryAttempts = 0
        private let onFinished: () -> Void

        init(
            pdfView: CustomPDFView,
            pageLayer: CALayer,
            tilesLayer: CALayer,
            page: PDFPage,
            dirtyPageRect: CGRect?,
            targetToken: Int,
            targetGeneration: Int?,
            initialCompletion: (() -> Void)?,
            onFinished: @escaping () -> Void
        ) {
            self.pdfView = pdfView
            self.observedPageLayer = pageLayer
            self.observedTilesLayer = tilesLayer
            self.page = page
            self.dirtyPageRect = dirtyPageRect
            self.targetToken = targetToken
            self.targetGeneration = targetGeneration
            self.onFinished = onFinished
            if let initialCompletion {
                self.completions.append(initialCompletion)
            }
            super.init()

            tilesLayer.addObserver(self, forKeyPath: "sublayers", options: [.new], context: nil)
            isObserving = true

            if !self.completions.isEmpty {
                startPollTimerIfNeeded()
            }

            let work = DispatchWorkItem { [weak self] in
                self?.finish(invokeCompletions: true)
            }
            timeoutWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }

        deinit {
            timeoutWorkItem?.cancel()
            pollTimer?.cancel()
            pollTimer = nil
            if isObserving, let layer = observedTilesLayer {
                layer.removeObserver(self, forKeyPath: "sublayers")
                isObserving = false
            }
        }

        func appendCompletion(_ completion: (() -> Void)?, dirtyPageRect: CGRect? = nil) {
            if let dirtyPageRect {
                if let existing = self.dirtyPageRect {
                    self.dirtyPageRect = existing.union(dirtyPageRect)
                } else {
                    self.dirtyPageRect = dirtyPageRect
                }
            }
            if let completion {
                completions.append(completion)
                startPollTimerIfNeeded()
            }
            evaluateProgress()
        }

        func cancel() {
            finish(invokeCompletions: false)
        }

        /// Stops observing and returns what was waiting, so a newer render can run it instead.
        /// Dropping these is what left a dragged figure's sprite pinned at its dropped position
        /// when ⌘Z arrived before the tiles had swapped.
        func cancelHandingOffCompletions() -> [() -> Void] {
            let pending = completions
            completions.removeAll()
            finish(invokeCompletions: false)
            return pending
        }

        private func startPollTimerIfNeeded() {
            guard pollTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in
                self?.evaluateProgress()
            }
            pollTimer = timer
            timer.resume()
        }

        override func observeValue(
            forKeyPath keyPath: String?,
            of object: Any?,
            change: [NSKeyValueChangeKey: Any]?,
            context: UnsafeMutableRawPointer?
        ) {
            // A worker can deliver the KVO callback. Read isObserving only on main
            // inside evaluateProgress, after any queued cancellation has taken effect.
            guard keyPath == "sublayers" else { return }
            if Thread.isMainThread {
                evaluateProgress()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.evaluateProgress()
                }
            }
        }

        private func evaluateProgress() {
            guard isObserving else { return }
            let status = inspectTileCoverage()
            if status.isReady {
                finish(invokeCompletions: true)
                return
            }

            guard let page,
                  let visibleDirtyPageRect = status.visibleDirtyPageRect,
                  recoveryAttempts < 2,
                  NativePDFPage.currentRenderToken(for: page) == targetToken,
                  Date().timeIntervalSince(lastRecoveryAt) >= 0.12,
                  let pv = pdfView,
                  let pageLayer = observedPageLayer else {
                return
            }

            let elapsed = Date().timeIntervalSince(createdAt)
            let finishedWithStaleTile = status.activeTopTilesSettled
                && !NativePDFPage.hasRenderedRegion(covering: visibleDirtyPageRect, atLeastToken: targetToken, for: page)
            let timedOutWaitingOnStaleTile = elapsed >= 0.45
                && !status.hasAnyWorkingIntersectingTile
                && NativePDFPage.hasStaleDraw(below: targetToken, intersecting: visibleDirtyPageRect, for: page)

            if finishedWithStaleTile || timedOutWaitingOnStaleTile {
                recoveryAttempts += 1
                lastRecoveryAt = Date()
                if pv.triggerNativeTileUpdate(on: pageLayer) {
                    if class_getInstanceVariable(type(of: pageLayer), "_generationCount") != nil,
                       let updatedGen = pageLayer.value(forKey: "_generationCount") as? Int {
                        self.targetGeneration = updatedGen
                    }
                }
            }
        }

        private func effectiveDirtyPageRect() -> CGRect? {
            guard let page else { return nil }
            let box = pdfView?.displayBox ?? .mediaBox
            let pageBounds = page.bounds(for: box)
            guard !pageBounds.isNull, !pageBounds.isEmpty else { return nil }
            var rect = dirtyPageRect.map { $0.intersection(pageBounds) } ?? pageBounds
            if rect.isNull || rect.isEmpty {
                rect = pageBounds
            }
            if let pv = pdfView,
               pv.bounds.width > 1, pv.bounds.height > 1,
               pv.visiblePages.contains(page) {
                let viewportInPage = pv.convert(pv.bounds, to: page).standardized
                let visible = rect.intersection(viewportInPage)
                return (!visible.isNull && !visible.isEmpty && visible.width > 0.5 && visible.height > 0.5) ? visible : nil
            }
            return rect
        }

        private struct CoverageStatus {
            let isReady: Bool
            let activeTopTilesSettled: Bool
            let hasAnyWorkingIntersectingTile: Bool
            let visibleDirtyPageRect: CGRect?
        }

        private func inspectTileCoverage() -> CoverageStatus {
            guard let page else {
                return CoverageStatus(isReady: true, activeTopTilesSettled: true, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: nil)
            }
            if NativePDFPage.currentRenderToken(for: page) > targetToken {
                return CoverageStatus(isReady: true, activeTopTilesSettled: true, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: nil)
            }
            guard let visibleDirtyPageRect = effectiveDirtyPageRect() else {
                return CoverageStatus(isReady: true, activeTopTilesSettled: true, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: nil)
            }
            guard let tilesLayer = observedTilesLayer else {
                return CoverageStatus(isReady: true, activeTopTilesSettled: true, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: visibleDirtyPageRect)
            }

            let allTiles = (tilesLayer.sublayers ?? []).filter {
                NSStringFromClass(type(of: $0)).contains("PDFPageLayerTile")
            }
            if allTiles.isEmpty {
                let ready = NativePDFPage.hasRenderedRegion(covering: visibleDirtyPageRect, atLeastToken: targetToken, for: page)
                return CoverageStatus(isReady: ready, activeTopTilesSettled: ready, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: visibleDirtyPageRect)
            }

            let box = pdfView?.displayBox ?? .mediaBox
            let displayDirtyRect = visibleDirtyPageRect.applying(page.transform(for: box)).standardized
            let intersecting = allTiles.filter { tile in
                tile.frame.intersects(displayDirtyRect.insetBy(dx: -1.5, dy: -1.5))
            }
            let candidates = intersecting.isEmpty ? ((dirtyPageRect == nil) ? allTiles : []) : intersecting
            if candidates.isEmpty {
                return CoverageStatus(isReady: false, activeTopTilesSettled: false, hasAnyWorkingIntersectingTile: false, visibleDirtyPageRect: visibleDirtyPageRect)
            }

            var anyWorking = false
            var topTileBySlot: [String: (gen: Int, tile: CALayer)] = [:]
            for tile in candidates {
                if Self.tileBoolProperty(tile, selectorName: "isWorking", ivarName: "isWorking") == true {
                    anyWorking = true
                }
                let gen = (class_getInstanceVariable(type(of: tile), "generationID") != nil)
                    ? ((tile.value(forKey: "generationID") as? Int) ?? 0)
                    : 0
                let slotKey = Self.slotKey(for: tile.frame)
                if let existing = topTileBySlot[slotKey] {
                    if gen >= existing.gen {
                        topTileBySlot[slotKey] = (gen, tile)
                    }
                } else {
                    topTileBySlot[slotKey] = (gen, tile)
                }
            }

            var topTilesSettled = !topTileBySlot.isEmpty && !anyWorking
            if topTilesSettled {
                for entry in topTileBySlot.values {
                    let tile = entry.tile
                    if Self.tileBoolProperty(tile, selectorName: "hasContent", ivarName: "hasContent") == false {
                        topTilesSettled = false
                        break
                    }
                    if tile.contents == nil {
                        topTilesSettled = false
                        break
                    }
                    if let targetGeneration, entry.gen < targetGeneration {
                        topTilesSettled = false
                        break
                    }
                }
            }

            let regionRendered = NativePDFPage.hasRenderedRegion(
                covering: visibleDirtyPageRect,
                atLeastToken: targetToken,
                for: page
            )
            return CoverageStatus(
                isReady: topTilesSettled && regionRendered,
                activeTopTilesSettled: topTilesSettled,
                hasAnyWorkingIntersectingTile: anyWorking,
                visibleDirtyPageRect: visibleDirtyPageRect
            )
        }

        private static func slotKey(for frame: CGRect) -> String {
            let x = Int((frame.origin.x * 10).rounded())
            let y = Int((frame.origin.y * 10).rounded())
            let w = Int((frame.size.width * 10).rounded())
            let h = Int((frame.size.height * 10).rounded())
            return "\(x)_\(y)_\(w)_\(h)"
        }

        private static func tileBoolProperty(_ tile: CALayer, selectorName: String, ivarName: String) -> Bool? {
            let sel = NSSelectorFromString(selectorName)
            if tile.responds(to: sel), class_getInstanceVariable(type(of: tile), ivarName) != nil {
                return tile.value(forKey: ivarName) as? Bool
            }
            return nil
        }

        private func finish(invokeCompletions: Bool) {
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            pollTimer?.cancel()
            pollTimer = nil
            if isObserving, let layer = observedTilesLayer {
                layer.removeObserver(self, forKeyPath: "sublayers")
            }
            isObserving = false
            observedTilesLayer = nil
            let pending = completions
            completions.removeAll()
            onFinished()
            if invokeCompletions {
                for cb in pending { cb() }
            }
        }
    }

    private var lastInvalidatedTokenByPage: [Int: Int] = [:]
    private var tileSwapObserversByPage: [Int: TileSwapObserver] = [:]
    private var backgroundCheck: DispatchWorkItem?
    private(set) var backgroundRecovery: Task<Void, Never>?
    weak var previewSource: PDFBackgroundDocument? {
        didSet {
            if oldValue !== previewSource {
                cancelPreviewRecovery()
                if previewSource != nil { scheduleBackgroundCheck() }
            }
        }
    }
    private var backgroundRecheckRequested = false
    private var syncedBackgrounds: [Int: (token: Int, request: PDFPreviewRequest, image: NSImage)] = [:]

    /// Set only after a managed window has flushed and permanently closed.
    /// SwiftUI can deliver one final update with its old document during teardown.
    private(set) var hasClosedManagedWindow = false

    weak var viewerCoordinator: PDFKitRepresentedView.Coordinator?

    func discardDisplayedContent() {
        hotspots = []
        hotspotsByPage = [:]
        hoveredHotspot = nil
        highlightedSelections = nil
        clearSelection()
        overlayView?.invalidateLoupeCache()
    }

    func detachFromClosedWindow() {
        hasClosedManagedWindow = true
        viewerCoordinator?.releaseClosedViewer()
        viewerCoordinator = nil
        discardDisplayedContent()
        document = nil
    }

    public override var document: PDFDocument? {
        didSet {
            if oldValue !== document {
                resetLiveRenderTracking()
            }
        }
    }

    private func resetLiveRenderTracking() {
        pendingInitialPage = nil
        hasLaidOutDocument = false
        isApplyingSmartScale = false
        for (_, obs) in tileSwapObserversByPage {
            obs.cancel()
        }
        tileSwapObserversByPage.removeAll()
        lastInvalidatedTokenByPage.removeAll()
        cancelPreviewRecovery()
        previewSource = nil
        syncedBackgrounds.removeAll()
        scrollSettleWorkItem?.cancel()
        scrollSettleWorkItem = nil
        prewarmDebounceWorkItem?.cancel()
        prewarmDebounceWorkItem = nil
        postScaleInvalidateWorkItem?.cancel()
        postScaleInvalidateWorkItem = nil
        interruptViewportRestoration()
        viewportAnchorDepth = 0
        isActivelyScrolling = false
        isInLiveScrollGesture = false
        overlayView?.cancelPendingImageDragOrResize()
    }

    /// Triggers PDFKit's page layer tiles to regenerate `IOSurface` tiles from `NativePDFPage` without changing zoom or scroll position.
    /// When `onTilesReady` is provided, it fires synchronously inside the main-thread CoreAnimation commit once all active tiles
    /// covering `dirtyPageRect` have finished rendering `targetToken`.
    public func invalidateRenderedPage(at pageIndex: Int, dirtyPageRect: CGRect? = nil, onTilesReady: (() -> Void)? = nil) {
        guard let doc = document,
              pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else {
            onTilesReady?()
            return
        }

        let targetToken = NativePDFPage.currentRenderToken(for: page)
        let alreadyInvalidated = (lastInvalidatedTokenByPage[pageIndex] == targetToken)
        let pageLayer = findPageLayer(for: page, pageIndex: pageIndex)

        let requestedReady = onTilesReady
        var onTilesReady = onTilesReady
        if !alreadyInvalidated {
            lastInvalidatedTokenByPage[pageIndex] = targetToken
            overlayView?.invalidateLoupeCache()
            // A newer render supersedes the one being waited on; whatever was waiting for that one
            // now waits for this one rather than being forgotten.
            let carried = tileSwapObserversByPage.removeValue(forKey: pageIndex)?.cancelHandingOffCompletions() ?? []
            if !carried.isEmpty {
                let own = onTilesReady
                onTilesReady = {
                    for completion in carried { completion() }
                    own?()
                }
            }

            if let pageLayer {
                let usedNativeUpdate = triggerNativeTileUpdate(on: pageLayer)
                if usedNativeUpdate,
                   let tilesLayer = findNamedSublayer("tilesLayer", in: pageLayer),
                   let sublayers = tilesLayer.sublayers,
                   sublayers.contains(where: { NSStringFromClass(type(of: $0)).contains("PDFPageLayerTile") }) {
                    let targetGen = (class_getInstanceVariable(type(of: pageLayer), "_generationCount") != nil)
                        ? (pageLayer.value(forKey: "_generationCount") as? Int)
                        : nil
                    let observer = TileSwapObserver(
                        pdfView: self,
                        pageLayer: pageLayer,
                        tilesLayer: tilesLayer,
                        page: page,
                        dirtyPageRect: dirtyPageRect,
                        targetToken: targetToken,
                        targetGeneration: targetGen,
                        initialCompletion: onTilesReady
                    ) { [weak self] in
                        self?.tileSwapObserversByPage.removeValue(forKey: pageIndex)
                    }
                    tileSwapObserversByPage[pageIndex] = observer
                } else {
                    onTilesReady?()
                }
            } else {
                onTilesReady?()
            }

            if requestedReady == nil {
                overlayView?.repaintWithHotspots()
            }
        } else {
            if let observer = tileSwapObserversByPage[pageIndex] {
                observer.appendCompletion(onTilesReady, dirtyPageRect: dirtyPageRect)
            } else {
                onTilesReady?()
            }
        }

        refreshBackgroundLayerIfNeeded(forPageAt: pageIndex, page: page)
    }

    /// A layer named "page index 10" must not match a request for page index 1.
    static func layerName(_ name: String, matchesPageIndex index: Int) -> Bool {
        guard let marker = name.range(of: "page index ") else { return false }
        let digits = name[marker.upperBound...].prefix { $0.isNumber }
        return Int(digits) == index
    }

    private func findPageLayer(for targetPage: PDFPage, pageIndex: Int) -> CALayer? {
        guard let rootLayer = self.documentView?.layer else { return nil }
        let pageSel = NSSelectorFromString("page")
        func walk(_ layer: CALayer) -> CALayer? {
            if NSStringFromClass(type(of: layer)) == "PDFPageLayer" {
                if layer.responds(to: pageSel),
                   let p = (layer as AnyObject).perform(pageSel)?.takeUnretainedValue() as? PDFPage {
                    if p === targetPage { return layer }
                } else if let name = layer.name, Self.layerName(name, matchesPageIndex: pageIndex) {
                    return layer
                }
            }
            for sub in layer.sublayers ?? [] {
                if let found = walk(sub) { return found }
            }
            return nil
        }
        return walk(rootLayer)
    }

    private func findNamedSublayer(_ name: String, in layer: CALayer) -> CALayer? {
        if layer.name == name { return layer }
        for sub in layer.sublayers ?? [] {
            if let found = findNamedSublayer(name, in: sub) { return found }
        }
        return nil
    }

    private func triggerNativeTileUpdate(on pageLayer: CALayer) -> Bool {
        let fastForceSel = NSSelectorFromString("_forceTileUpdate")
        if pageLayer.responds(to: fastForceSel) {
            _ = (pageLayer as AnyObject).perform(fastForceSel)
            return true
        }
        let clearSel = NSSelectorFromString("clearTiles")
        let needsTilesSel = NSSelectorFromString("setNeedsTilesUpdate")
        if pageLayer.responds(to: clearSel) && pageLayer.responds(to: needsTilesSel) {
            _ = (pageLayer as AnyObject).perform(clearSel)
            _ = (pageLayer as AnyObject).perform(needsTilesSel)
            return true
        }
        let publicForceSel = NSSelectorFromString("forceTileUpdate")
        if pageLayer.responds(to: publicForceSel) {
            _ = (pageLayer as AnyObject).perform(publicForceSel)
            return true
        }
        // Defensive fallback only if Apple renames all PDFPageLayer tile-update methods in a future macOS.
        func markTiles(in layer: CALayer) {
            if NSStringFromClass(type(of: layer)).contains("PDFPageLayerTile") {
                layer.setNeedsDisplay()
            }
            for sub in layer.sublayers ?? [] { markTiles(in: sub) }
        }
        markTiles(in: pageLayer)
        return false
    }

    /// PDFKit may reuse a neighboring page's low-resolution background across a
    /// continuous-mode jump. A portrait bitmap stretched onto a slide is not a
    /// usable preview, even when PDFView.currentPage identifies the right sheet.
    static func backgroundMismatch(image: CGSize, page: CGSize) -> Bool {
        guard [image.width, image.height, page.width, page.height].allSatisfy({ $0.isFinite && $0 > 0 }),
              min(image.width, image.height) >= 16 else { return false }
        let ratio = (image.width / image.height) / (page.width / page.height)
        return ratio < 0.94 || ratio > 1.06
    }

    private func scheduleBackgroundCheck() {
        backgroundCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.repairVisibleBackground() }
        backgroundCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: check)
    }

    func cancelPreviewRecovery() {
        backgroundCheck?.cancel()
        backgroundCheck = nil
        backgroundRecovery?.cancel()
        backgroundRecovery = nil
        backgroundRecheckRequested = false
    }

    func repairVisibleBackground() {
        if backgroundRecovery != nil {
            backgroundRecheckRequested = true
            return
        }
        guard !isInLiveScrollGesture, !isActivelyScrolling,
              window != nil, let doc = document, !doc.isLocked,
              let page = anchoredVisiblePage() ?? currentPage, page.document === doc else { return }
        let index = doc.index(for: page)
        guard index != NSNotFound, let layer = findPageLayer(for: page, pageIndex: index),
              let bg = findNamedSublayer("backgroundLayer", in: layer),
              NativePDFPage.currentRenderToken(for: page) == 0 else { return }

        // Only intervene on empty paper or a demonstrably stretched preview.
        let wasEmpty = bg.contents == nil
        let old = bg.contents as? NSImage
        guard wasEmpty || old.map({ Self.backgroundMismatch(image: $0.size, page: layer.bounds.size) }) == true,
              let request = PDFPreviewRequest(page: page, index: index, count: doc.pageCount, box: displayBox),
              wasEmpty || old.map({ Self.backgroundMismatch(image: $0.size, page: request.displayRect.size) }) == true
        else { return }

        let source = previewSource
        if let url = doc.documentURL, source?.sourceURL != url.standardizedFileURL { return }
        backgroundRecovery = Task(priority: .userInitiated) { @MainActor [weak self, weak page, weak doc, weak bg, weak old] in
            guard !Task.isCancelled else { return }
            let bitmap: CGImage?
            if let source {
                bitmap = await source.preview(request)
            } else {
                // A standalone in-memory PDFView has no file to reopen. Its
                // page must stay on the main actor, even when recovery fails.
                bitmap = page?.pageRef.flatMap { request.render($0) }
            }
            // A cancelled completion must not clear a new document's task.
            guard !Task.isCancelled, let self else { return }
            self.backgroundRecovery = nil
            if self.backgroundRecheckRequested {
                self.backgroundRecheckRequested = false
                self.scheduleBackgroundCheck()
            }
            guard let bitmap, let doc, self.document === doc, self.previewSource === source,
                  !self.isInLiveScrollGesture, !self.isActivelyScrolling,
                  let page, request.matches(page, in: doc, box: self.displayBox),
                  NativePDFPage.currentRenderToken(for: page) == 0,
                  self.window != nil, (self.anchoredVisiblePage() ?? self.currentPage) === page,
                  let bg, wasEmpty ? bg.contents == nil : (old != nil && (bg.contents as? NSImage) === old),
                  let current = self.findPageLayer(for: page, pageIndex: index),
                  self.findNamedSublayer("backgroundLayer", in: current) === bg else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bg.contents = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
            CATransaction.commit()
        }
    }

    /// Re-synchronizes `PDFPageLayer.backgroundLayer` and `PDFPageBackgroundManager` for edited pages
    /// when scrolling brings them back after cache eviction or when live edits commit.
    func syncVisibleEditedPageBackgrounds() {
        guard let doc = document else { return }
        scheduleBackgroundCheck()
        for page in visiblePages {
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { continue }
            if NativePDFPage.liveRevision(for: page) > 0 || syncedBackgrounds[idx] != nil {
                refreshBackgroundLayerIfNeeded(forPageAt: idx, page: page)
            }
        }
    }

    private func refreshBackgroundLayerIfNeeded(forPageAt pageIndex: Int, page: PDFPage) {
        guard let doc = document else { return }
        if let store = PDFImageLayerStore.store(for: doc), store.hasHiddenDragItem(onPage: pageIndex) {
            return
        }
        guard NativePDFPage.liveRevision(for: page) > 0 || syncedBackgrounds[pageIndex] != nil else {
            return
        }

        let snapshot = PDFImageLayerLivePageRegistry.shared.snapshot(for: page)
        let token = snapshot.renderToken
        if let cached = syncedBackgrounds[pageIndex], cached.token == token,
           cached.request.matches(page, in: doc, box: displayBox) {
            let pageLayer = findPageLayer(for: page, pageIndex: pageIndex)
            let bgLayer = pageLayer.flatMap { findNamedSublayer("backgroundLayer", in: $0) }
            if bgLayer == nil || (bgLayer?.contents as? NSImage) === cached.image {
                return
            }
            applyBackgroundImage(cached.image, forPageAt: pageIndex, page: page)
            return
        }

        guard let request = PDFPreviewRequest(page: page, index: pageIndex, count: doc.pageCount, box: displayBox) else { return }
        let install: @MainActor (CGImage?) -> Void = { [weak self, weak doc, weak page] bitmap in
            guard let self, let bitmap, let doc, self.document === doc,
                  let page, request.matches(page, in: doc, box: self.displayBox),
                  NativePDFPage.currentRenderToken(for: page) == token else { return }
            let image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
            self.syncedBackgrounds[pageIndex] = (token, request, image)
            self.applyBackgroundImage(image, forPageAt: pageIndex, page: page)
        }

        // A revert can have a nonzero token with no patch. The file may
        // already contain the edit, so only the live baseline is authoritative.
        guard let cgDoc = snapshot.cgDoc, let cgPage = snapshot.cgPage else {
            install(page.pageRef.flatMap { request.render($0) })
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let bitmap = withExtendedLifetime(cgDoc) { request.render(cgPage) }
            DispatchQueue.main.async { install(bitmap) }
        }
    }

    private func applyBackgroundImage(_ bgImage: NSImage, forPageAt pageIndex: Int, page: PDFPage) {
        if let docView = self.documentView {
            let bgMgrSel = NSSelectorFromString("pageBackgroundManager")
            if docView.responds(to: bgMgrSel),
               let bgMgr = (docView as AnyObject).perform(bgMgrSel)?.takeUnretainedValue() {
                let forceSetSel = NSSelectorFromString("forceSetBackgroundImage:forPageIndex:")
                if bgMgr.responds(to: forceSetSel),
                   let imp = class_getMethodImplementation(type(of: bgMgr), forceSetSel) {
                    typealias ForceSetFn = @convention(c) (AnyObject, Selector, NSImage, UInt) -> Void
                    let fn = unsafeBitCast(imp, to: ForceSetFn.self)
                    fn(bgMgr, forceSetSel, bgImage, UInt(pageIndex))
                }
            }
        }
        if let pageLayer = findPageLayer(for: page, pageIndex: pageIndex),
           let bgLayer = findNamedSublayer("backgroundLayer", in: pageLayer),
           (bgLayer.contents as? NSImage) !== bgImage {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.contents = bgImage
            CATransaction.commit()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelPreviewRecovery()
            for (_, obs) in tileSwapObserversByPage {
                obs.cancel()
            }
            tileSwapObserversByPage.removeAll()
            scrollSettleWorkItem?.cancel()
            scrollSettleWorkItem = nil
            prewarmDebounceWorkItem?.cancel()
            prewarmDebounceWorkItem = nil
            postScaleInvalidateWorkItem?.cancel()
            postScaleInvalidateWorkItem = nil
            postResizeAnchorWorkItem?.cancel()
            postResizeAnchorWorkItem = nil
            isActivelyScrolling = false
            isInLiveScrollGesture = false
        }
        self.wantsLayer = true
        self.layer?.drawsAsynchronously = true
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType"), .png, .tiff])
        setupOverlayIfNeeded()
    }

    // MARK: - Drag and Drop Destination for PDF Replacement & Image Insertion
    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pboard = sender.draggingPasteboard
        if let types = pboard.types,
           types.contains(.fileURL)
            || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
            || types.contains(.png)
            || types.contains(.tiff) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pboard = sender.draggingPasteboard
        if let types = pboard.types,
           types.contains(.fileURL)
            || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
            || types.contains(.png)
            || types.contains(.tiff) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // Prevent self-drop duplication when an in-app dragged figure lands back on its own canvas.
        if let src = sender.draggingSource as? NSView,
           src === self || src.isDescendant(of: self) || src === self.overlayView {
            return false
        }
        if handleDraggedPasteboard(sender.draggingPasteboard, atWindowPoint: sender.draggingLocation) {
            return true
        }
        return super.performDragOperation(sender)
    }

    @discardableResult
    public func handleDraggedPasteboard(_ pboard: NSPasteboard, atWindowPoint windowPoint: NSPoint) -> Bool {
        let imageExts = NativePDFExtractor.supportedImageFileExtensions
        let viewPt = self.convert(windowPoint, from: nil)
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            if let docURL = urls.first(where: { PDFFileIdentifier.isPDF($0) }) {
                self.onPDFDropped?(docURL)
                return true
            }
            if let imgURL = urls.first(where: { imageExts.contains($0.pathExtension.lowercased()) }),
               let decoded = NativePDFExtractor.decodeFullResolutionImage(at: imgURL) {
                insertImage(decoded.image, cgImage: decoded.cgImage, atViewPoint: viewPt)
                return true
            }
        }
        if let files = pboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            if let first = files.first(where: { PDFFileIdentifier.isPDF(URL(fileURLWithPath: $0)) }) {
                self.onPDFDropped?(URL(fileURLWithPath: first))
                return true
            }
            if let firstImg = files.first(where: { imageExts.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }),
               let decoded = NativePDFExtractor.decodeFullResolutionImage(at: URL(fileURLWithPath: firstImg)) {
                insertImage(decoded.image, cgImage: decoded.cgImage, atViewPoint: viewPt)
                return true
            }
        }
        for pbType in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pboard.data(forType: pbType),
               let src = CGImageSourceCreateWithData(data as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                insertImage(nsImg, cgImage: cg, atViewPoint: viewPt)
                return true
            }
        }
        return false
    }

    @discardableResult
    public func pasteImageFromPasteboard(
        atViewPoint viewPoint: NSPoint? = nil,
        atPagePoint explicitPagePoint: CGPoint? = nil,
        onPage explicitPage: PDFPage? = nil
    ) -> Bool {
        guard let doc = document,
              let best = NativePDFExtractor.shared.readBestPasteboardImage() else {
            return false
        }
        let targetPage: PDFPage
        let targetCenter: CGPoint?
        if let explicitPage {
            targetPage = explicitPage
            targetCenter = explicitPagePoint
        } else if let vp = viewPoint, let hitPage = self.page(for: vp, nearest: true) {
            targetPage = hitPage
            targetCenter = self.convert(vp, to: hitPage)
        } else {
            guard let fallbackPage = self.currentPage ?? doc.page(at: 0) else { return false }
            targetPage = fallbackPage
            let pageIdx = doc.index(for: targetPage)
            let pageBounds = targetPage.bounds(for: .mediaBox)
            if let normCenter = best.normalizedCenter {
                let isSameDocument = (best.sourceDocumentURL == nil || best.sourceDocumentURL == doc.documentURL)
                let isSameSlide = isSameDocument && (best.sourcePageIndex == pageIdx)
                let rawX = pageBounds.minX + normCenter.x * pageBounds.width + (isSameSlide ? 18.0 : 0.0)
                let rawY = pageBounds.minY + normCenter.y * pageBounds.height - (isSameSlide ? 18.0 : 0.0)
                targetCenter = CGPoint(x: rawX, y: rawY)
            } else {
                targetCenter = nil
            }
        }

        insertImage(
            best.image,
            cgImage: best.cgImage,
            preferredPointSize: best.pointSize,
            onPage: targetPage,
            atPagePoint: targetCenter
        )
        return true
    }

    public func insertImage(
        _ image: NSImage,
        cgImage explicitCGImage: CGImage? = nil,
        preferredPointSize: CGSize? = nil,
        atViewPoint viewPoint: NSPoint? = nil,
        onPage explicitPage: PDFPage? = nil,
        atPagePoint explicitPagePoint: CGPoint? = nil
    ) {
        guard let doc = document else { return }
        let targetPage: PDFPage?
        let pagePt: CGPoint?
        if let explicitPage {
            targetPage = explicitPage
            pagePt = explicitPagePoint
        } else if let vp = viewPoint, let hitPage = self.page(for: vp, nearest: true) {
            targetPage = hitPage
            pagePt = self.convert(vp, to: hitPage)
        } else {
            targetPage = self.currentPage ?? doc.page(at: 0)
            pagePt = explicitPagePoint
        }
        guard let page = targetPage else { return }
        let pageIdx = doc.index(for: page)
        let store = PDFImageLayerStore.configureDocument(doc)
        guard let item = store.insertImage(
            image,
            cgImage: explicitCGImage,
            preferredPointSize: preferredPointSize,
            on: page,
            at: pagePt,
            undoManager: self.window?.undoManager
        ) else { return }
        overlayView?.selectImageLayerItem(item, on: page)
        if pageIdx != NSNotFound {
            invalidateRenderedPage(at: pageIdx)
        }
        onCustomToast?("✓ Image placed on slide (drag to move, corners to resize)")
    }

    public func syncMultiSelection(with hotspots: [Hotspot]) {
        overlayView?.syncMultiSelection(with: hotspots)
    }

    public func clearMultiSelection() {
        overlayView?.clearMultiSelection()
    }

    private var hasLaidOutDocument = false
    private weak var pendingInitialPage: PDFPage?

    public override func layout() {
        super.layout()
        setupOverlayIfNeeded()
        overlayView?.frame = bounds
        overlayView?.syncHardwareDragLayers()

        // SwiftUI can propose a valid width several passes before the canvas has
        // a usable height. Do not spend the document's initial fit on that frame.
        guard !hasLaidOutDocument, bounds.width > 50, bounds.height > 50,
              let targetPage = pendingInitialPage ?? currentPage ?? anchoredVisiblePage() else { return }
        hasLaidOutDocument = true
        pendingInitialPage = nil
        if isSmartFitActive {
            applySmartScale(for: targetPage)
        } else {
            performAnchoredViewportChange {
                if autoScales { scaleFactor = scaleFactorForSizeToFit }
                centerHorizontally()
            }
        }
    }

    private func setupOverlayIfNeeded() {
        if overlayView == nil {
            let ov = PDFOverlayView(frame: bounds)
            ov.pdfView = self
            ov.autoresizingMask = [.width, .height]
            ov.wantsLayer = true
            self.addSubview(ov, positioned: .above, relativeTo: nil)
            self.overlayView = ov
        }
    }

    public var isLoupeActive: Bool = false {
        didSet {
            guard isLoupeActive != oldValue else { return }
            overlayView?.isLoupeEnabled = isLoupeActive
            if !isLoupeActive {
                if let last = overlayView?.lastLoupeDirtyRect {
                    overlayView?.setNeedsDisplay(last)
                    overlayView?.lastLoupeDirtyRect = nil
                }
                overlayView?.currentMousePoint = nil
                if !(overlayView?.isOptionKeyPressed ?? false) {
                    overlayView?.invalidateLoupeCache()
                }
            }
            if isLoupeActive {
                hoveredHotspot = nil
            }
            overlayView?.syncHardwareDragLayers()
            overlayView?.repaintWithHotspots()
        }
    }

    /// Returns active `.image` hotspots for `page` (excluding deleted/relocated originals and exposing live moved/inserted figures).
    public func activeImageHotspots(on page: PDFPage, pageIndex: Int) -> [Hotspot] {
        let base = preparedHotspots(forPage: pageIndex).images
        guard let doc = document,
              let store = PDFImageLayerStore.store(for: doc) else {
            return base
        }
        return store.liveImageHotspots(on: page, pageIndex: pageIndex, baseHotspots: base)
    }

    public func image(for hotspot: Hotspot, on page: PDFPage? = nil, forceRetinaCrop: Bool = false) -> NSImage? {
        let targetPage = page ?? document?.page(at: hotspot.pageIndex) ?? currentPage
        guard let p = targetPage else { return nil }
        if !forceRetinaCrop,
           let doc = p.document ?? document,
           let store = PDFImageLayerStore.store(for: doc) {
            let pIdx = doc.index(for: p)
            if pIdx != NSNotFound,
               let item = store.existingItem(for: hotspot, on: pIdx),
               let cgImg = item.cgImage {
                return NSImage(cgImage: cgImg, size: item.rect.size)
            }
        }
        return NativePDFExtractor.shared.extractImage(for: hotspot, on: p, forceRetinaCrop: forceRetinaCrop)
    }

    public func cropAndCopy(page: PDFPage, cropRect: CGRect, viewportScale: CGFloat = 1.0) {
        // Adaptive high-DPI rendering: matches native pixel density of any embedded high-res figures
        // inside `cropRect` (minimum 3× Retina, scaling up when zoomed in or snipping dense photos).
        let clampedCrop = cropRect.intersection(page.bounds(for: .mediaBox)).standardized
        let effectiveCrop = (!clampedCrop.isNull && clampedCrop.width >= 2 && clampedCrop.height >= 2) ? clampedCrop : cropRect

        // One page scan serves both decisions: whether the region can come from a figure's own embedded
        // pixels (cropped losslessly), and otherwise what density to render the page region at.
        let pageIndex = self.document?.index(for: page) ?? NSNotFound
        let baseData: Data? = {
            guard let document = self.document, pageIndex != NSNotFound else { return nil }
            return PDFImageLayerStore.configureDocument(document).ensureBaseData()
        }()
        let resolved = NativePDFExtractor.shared.snipImage(
            for: effectiveCrop,
            on: page,
            pageIndex: pageIndex == NSNotFound ? 0 : pageIndex,
            baseData: baseData,
            cacheHandle: self.document.map { PDFContentStreamEditor.documentCache(for: $0) },
            viewportScale: viewportScale
        )
        let image = resolved.image
        let isVectorRegion = (resolved.provenance == .vector)
        // Only attach the PDF slice when it is the truer representation; for raster pixels it would
        // be a page crop with the slide background baked in.
        let vectorData = isVectorRegion
            ? NativePDFExtractor.shared.extractVectorPDFSlice(from: page, pdfRect: effectiveCrop)
            : nil

        guard NativePDFExtractor.shared.writeImageToPasteboard(
            image, name: "snip_hd", vectorPDFData: vectorData,
            isVectorSource: vectorData != nil, pdfPointSize: image.size
        ) else {
            onToolModeDeactivated?()
            onCustomToast?("Could not copy the snip.")
            return
        }
        // Say which tier the snip came from: authentic pixels, a vector slice, or a page render.
        let report = NativePDFExtractor.shared.sourceReport(
            for: resolved.provenance, image: image
        )
        let label = isVectorRegion && vectorData == nil
            ? "High-resolution pixels \(report.pixelWidth)×\(report.pixelHeight)" : report.label
        onSnipCopied?(label)
    }
}


// MARK: - Per-Page Hotspot Overlay

extension CustomPDFView: PDFPageOverlayViewProvider {
    public func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        let overlay = HotspotPageOverlayView(pdfView: self, page: page)
        pageHotspotOverlays.add(overlay)
        return overlay
    }

    public func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: NSView, for page: PDFPage) {
        // Nothing to do: the registry holds overlays weakly and lets go of this one when PDFKit does.
    }
}

