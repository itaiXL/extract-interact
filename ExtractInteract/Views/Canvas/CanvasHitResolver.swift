import AppKit
import PDFKit

/// Semantic target beneath a pointer coordinate inside `PDFOverlayView`.
/// Used uniformly by `hitTest(_:)`, `mouseMoved(with:)`, and `mouseDown(with:)`
/// so hover highlights, cursors, and click actions never disagree.
@MainActor
enum CanvasHitTarget {
    case activeInlineEditor(NSTextView)
    case selectionActionBar(PDFOverlayView.SelectionBarAction)
    case selectedTextBoxHandle(PDFOverlayView.ResizeHandle, PDFAnnotation, PDFPage)
    case selectedImageHandle(PDFOverlayView.ResizeHandle, ImageLayerItem, PDFPage)
    case explicitToolMode
    case freeTextAnnotation(PDFAnnotation, PDFPage)
    case stickyNoteAnnotation(PDFAnnotation, PDFPage)
    case otherInteractiveAnnotation(PDFAnnotation, PDFPage)
    case pdfLink(PDFAnnotation, PDFPage)
    case committedTextLayer(TextLayerItem, PDFPage, Int)
    case editableNativeText(page: PDFPage, pagePoint: CGPoint, textHotspot: Hotspot?)
    case figureItem(item: ImageLayerItem, page: PDFPage, pageIndex: Int, matchingHotspot: Hotspot?)
    case figureHotspot(Hotspot, PDFPage)
    case readModeTextHotspot(Hotspot, PDFPage)
    case none
}

@MainActor
enum CanvasHitResolver {

    static func resolve(
        at overlayPoint: NSPoint,
        overlay: PDFOverlayView,
        pdfView: CustomPDFView
    ) -> CanvasHitTarget {
        let viewport = overlay.visibleDocumentViewport()
        guard viewport.contains(overlayPoint) else { return .none }

        // 1. Active inline text editor captures clicks inside its own frame.
        if let tv = overlay.inlineTextView, tv.frame.contains(overlayPoint) {
            return .activeInlineEditor(tv)
        }

        // 2. Floating selection action bar (Copy / Duplicate / Delete) beats handles, text, and figures.
        if let action = overlay.hitTestSelectionActionBar(at: overlayPoint) {
            return .selectionActionBar(action)
        }

        // 3. Active selection resize handles (inward-clamped on viewport/full-bleed edges).
        if overlay.inlineTextView == nil,
           let selAnn = overlay.selectedTextAnnotation,
           let selPage = overlay.selectedTextAnnotationPage,
           let handle = overlay.resizeHandleHitTest(at: overlayPoint, forPdfRect: selAnn.bounds, on: selPage, isTextBox: true) {
            return .selectedTextBoxHandle(handle, selAnn, selPage)
        }
        if let selImg = overlay.activeSelectedImageDisplay(),
           let handle = overlay.resizeHandleHitTest(at: overlayPoint, forPdfRect: selImg.rect, on: selImg.page, isTextBox: false) {
            return .selectedImageHandle(handle, selImg.item, selImg.page)
        }

        // 4. Explicit tool modes (Snip, Sticky Note, Click-to-place Text Box, Multi-Select).
        if pdfView.isSnipModeActive || pdfView.isAddNoteModeActive || pdfView.isAddTextBoxModeActive || pdfView.isMultiSelectModeActive {
            return .explicitToolMode
        }

        let mouseLocInPDF = overlay.convert(overlayPoint, to: pdfView)
        guard let page = pdfView.page(for: mouseLocInPDF, nearest: false),
              let doc = pdfView.document else {
            return .none
        }
        let pagePoint = pdfView.convert(mouseLocInPDF, to: page)
        let pageIndex = doc.index(for: page)
        let linkAnn = linkAnnotation(at: pagePoint, on: page)

        if pdfView.isImageEditModeActive {
            // 5a. Existing FreeText box annotation (clickable/draggable/editable in Edit Mode).
            if let (ann, annPage) = overlay.annotation(at: overlayPoint), ann.type == "FreeText" {
                return .freeTextAnnotation(ann, annPage)
            }

            // 5b. Existing committed content-stream TextLayerItem.
            if !pdfView.isHighlighterActive,
               let (tItem, tPage, tPageIdx) = overlay.textLayerItem(at: overlayPoint) {
                return .committedTextLayer(tItem, tPage, tPageIdx)
            }

            // 5c. Editable native PDF text directly under cursor (beats background/large figures).
            if !pdfView.isHighlighterActive {
                let store = PDFImageLayerStore.store(for: doc)
                let alreadyConsumed = store?.hasConsumedOriginalText(at: pagePoint, on: page) ?? false
                if !alreadyConsumed {
                    if overlay.isEditableTextPoint(pagePoint, on: page) {
                        let matchingSpot = editableTextHotspot(at: pagePoint, on: page, pageIndex: pageIndex, pdfView: pdfView)
                        return .editableNativeText(page: page, pagePoint: pagePoint, textHotspot: matchingSpot)
                    }
                    if pdfView.isTextHotspotsVisible,
                       let textSpot = editableTextHotspot(at: pagePoint, on: page, pageIndex: pageIndex, pdfView: pdfView),
                       overlay.isEditableTextPoint(pagePoint, on: page) {
                        return .editableNativeText(page: page, pagePoint: pagePoint, textHotspot: textSpot)
                    }
                }
            }

            // 5d. Unified smallest-area figure selection across tracked ImageLayerItems + baseline Hotspots.
            if !pdfView.isHighlighterActive, pageIndex != NSNotFound,
               let figureTarget = smallestAreaFigure(at: pagePoint, on: page, pageIndex: pageIndex, document: doc, pdfView: pdfView) {
                return figureTarget
            }

            // 5e. Sticky notes ONLY (Highlights/Underlines/Shapes/Links never hijack Edit Mode).
            if !pdfView.isHighlighterActive,
               let (ann, annPage) = overlay.annotation(at: overlayPoint),
               ann.type == "Text" {
                return .stickyNoteAnnotation(ann, annPage)
            }

            return .none
        }

        // 6. Read Mode priority: PDF links -> interactive annotations -> smallest-area hotspot.
        if let linkAnn {
            return .pdfLink(linkAnn, page)
        }

        if !pdfView.isHighlighterActive,
           let (ann, annPage) = overlay.annotation(at: overlayPoint),
           overlay.isInteractive(ann, on: annPage) {
            if ann.type == "FreeText" { return .freeTextAnnotation(ann, annPage) }
            if ann.type == "Text" { return .stickyNoteAnnotation(ann, annPage) }
            return .otherInteractiveAnnotation(ann, annPage)
        }

        if !pdfView.isHighlighterActive,
           let (spot, hitPage) = overlay.hotspot(at: overlayPoint) {
            if spot.kind == .image && (spot.isVectorGraphic || (spot.width * spot.height) >= 0.35) {
                let ptInHitPage = pdfView.convert(mouseLocInPDF, to: hitPage)
                // PDFKit can return the nearest heading even deep inside an
                // unrelated photograph. Yield only to a word under the pointer.
                if let wordSel = hitPage.selectionForWord(at: ptInHitPage),
                   wordSel.bounds(for: hitPage).contains(ptInHitPage),
                   !(wordSel.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                    return .none
                }
            }
            return spot.kind == .image ? .figureHotspot(spot, hitPage) : .readModeTextHotspot(spot, hitPage)
        }

        return .none
    }

    private static func linkAnnotation(at pagePoint: CGPoint, on page: PDFPage) -> PDFAnnotation? {
        page.annotations.first {
            ($0.type == "Link" || $0.destination != nil || $0.url != nil || $0.action != nil)
                && $0.bounds.contains(pagePoint)
        }
    }

    private static func editableTextHotspot(
        at pagePoint: CGPoint,
        on page: PDFPage,
        pageIndex: Int,
        pdfView: CustomPDFView
    ) -> Hotspot? {
        guard pageIndex != NSNotFound else { return nil }
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let texts = pdfView.preparedHotspots(forPage: pageIndex).texts
        return texts
            .filter { h in
                !h.isInvisibleOCR
                    && !(h.text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && h.pdfRect(in: pageBounds, rotation: page.rotation).contains(pagePoint)
            }
            .min { ($0.width * $0.height) < ($1.width * $1.height) }
    }

    private static func smallestAreaFigure(
        at pagePoint: CGPoint,
        on page: PDFPage,
        pageIndex: Int,
        document: PDFDocument,
        pdfView: CustomPDFView
    ) -> CanvasHitTarget? {
        struct Candidate {
            let area: CGFloat
            let drawIndex: Int?
            let isTracked: Bool
            let order: Int
            let target: CanvasHitTarget
        }

        let store = PDFImageLayerStore.store(for: document)
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let activeSpots = pdfView.isImageHotspotsVisible ? pdfView.activeImageHotspots(on: page, pageIndex: pageIndex) : []
        var spotByID: [UUID: Hotspot] = [:]
        for s in activeSpots {
            spotByID[s.id] = s
        }

        var candidates: [Candidate] = []
        var handledIDs = Set<UUID>()
        var orderCounter = 0

        if let store {
            for item in store.nonDeletedItems(onPage: pageIndex) {
                handledIDs.insert(item.id)
                if let srcID = item.sourceHotspot?.id {
                    handledIDs.insert(srcID)
                }
                guard item.contains(pagePoint) else { continue }
                let area = max(1.0, item.rect.width * item.rect.height)
                let matchingSpot = spotByID[item.id] ?? item.sourceHotspot.flatMap { spotByID[$0.id] } ?? item.sourceHotspot
                candidates.append(Candidate(
                    area: area,
                    drawIndex: item.sourceHotspot?.drawIndex,
                    isTracked: true,
                    order: orderCounter,
                    target: .figureItem(item: item, page: page, pageIndex: pageIndex, matchingHotspot: matchingSpot)
                ))
                orderCounter += 1
            }
        }

        for spot in activeSpots where spot.kind == .image && !spot.isInvisibleOCR {
            if handledIDs.contains(spot.id) { continue }
            if store?.existingItem(for: spot, on: pageIndex)?.isDeleted == true { continue }
            let pdfRect = spot.pdfRect(in: pageBounds, rotation: page.rotation)
            guard spot.contains(pagePoint, inFrame: pdfRect) else { continue }
            let area = max(1.0, pdfRect.width * pdfRect.height)
            candidates.append(Candidate(
                area: area,
                drawIndex: spot.drawIndex,
                isTracked: false,
                order: orderCounter,
                target: .figureHotspot(spot, page)
            ))
            orderCounter += 1
        }

        guard let winner = candidates.min(by: { a, b in
            if abs(a.area - b.area) > 1e-9 * pageBounds.width * pageBounds.height { return a.area < b.area }
            if let ai = a.drawIndex, let bi = b.drawIndex, ai != bi { return ai > bi }
            if a.isTracked != b.isTracked { return a.isTracked }
            return a.order > b.order
        }) else {
            return nil
        }
        return winner.target
    }
}
