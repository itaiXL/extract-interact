import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

extension PDFOverlayView {

    // MARK: - Student Annotation Hit Testing (Across all visible pages)

    /// Ignore an incomplete final /QuadPoints group in a malformed markup annotation.
    static func completeQuadOffsets(pointCount: Int) -> StrideTo<Int> {
        stride(from: 0, to: pointCount - pointCount % 4, by: 4)
    }

    public func annotation(at overlayPoint: NSPoint) -> (annotation: PDFAnnotation, page: PDFPage)? {
        guard let pdfView = pdfView else { return nil }
        let viewport = visibleDocumentViewport()
        guard viewport.contains(overlayPoint) else { return nil }

        let mouseLocInPdfView = self.convert(overlayPoint, to: pdfView)
        guard let page = pdfView.page(for: mouseLocInPdfView, nearest: false) else { return nil }
        let pagePoint = pdfView.convert(mouseLocInPdfView, to: page)

        // 1. First test sticky note badges (.text annotations) with generous 26x26 click target
        for ann in page.annotations where ann.shouldDisplay {
            if ann.type == "Text" {
                let hitRect = ann.bounds.insetBy(dx: -8, dy: -8)
                if hitRect.contains(pagePoint) {
                    return (ann, page)
                }
            }
        }

        // 2. Test highlights, underlines, and strikethroughs
        for ann in page.annotations where ann.shouldDisplay {
            guard let typeStr = ann.type, typeStr != "Text" else { continue }
            if typeStr == "Highlight" || typeStr == "Underline" || typeStr == "StrikeOut" {
                if let quads = ann.quadrilateralPoints, quads.count >= 4 {
                    for i in Self.completeQuadOffsets(pointCount: quads.count) {
                        let p1 = quads[i].pointValue
                        let p2 = quads[i+1].pointValue
                        let p3 = quads[i+2].pointValue
                        let p4 = quads[i+3].pointValue
                        let minX = min(p1.x, p2.x, p3.x, p4.x)
                        let maxX = max(p1.x, p2.x, p3.x, p4.x)
                        let minY = min(p1.y, p2.y, p3.y, p4.y)
                        let maxY = max(p1.y, p2.y, p3.y, p4.y)
                        let segRect = CGRect(x: ann.bounds.origin.x + minX, y: ann.bounds.origin.y + minY, width: maxX - minX, height: maxY - minY).insetBy(dx: -2, dy: -2)
                        if segRect.contains(pagePoint) {
                            return (ann, page)
                        }
                    }
                } else if ann.bounds.insetBy(dx: -2, dy: -2).contains(pagePoint) {
                    return (ann, page)
                }
            }
        }

        // 3. Test FreeText, Stamp, Ink, and Shape annotations with generous hit targets (at least 8x8 expansion for tiny dots)
        for ann in page.annotations where ann.shouldDisplay {
            if !isInteractive(ann, on: page) { continue }
            guard let typeStr = ann.type, typeStr != "Text" && typeStr != "Highlight" && typeStr != "Underline" && typeStr != "StrikeOut" else { continue }
            // Ignore PDF document navigation links, widgets, popups
            if typeStr == "Link" || typeStr == "Popup" || typeStr == "Widget" || ann.destination != nil || ann.url != nil {
                continue
            }
            let b = ann.bounds
            let w = max(b.width, 14.0)
            let h = max(b.height, 14.0)
            let hitRect = CGRect(
                x: b.midX - w / 2.0,
                y: b.midY - h / 2.0,
                width: w,
                height: h
            ).insetBy(dx: -6, dy: -6)
            
            if hitRect.contains(pagePoint) {
                return (ann, page)
            }
        }

        if let ann = page.annotation(at: pagePoint), ann.shouldDisplay, isInteractive(ann, on: page) {
            let typeStr = ann.type ?? ""
            if typeStr != "Link" && typeStr != "Popup" && typeStr != "Widget" && ann.destination == nil && ann.url == nil {
                return (ann, page)
            }
        }

        return nil
    }

    public func recordFor(annotation ann: PDFAnnotation, on page: PDFPage) -> StudentAnnotationRecord {
        let doc = pdfView?.document
        let pageIndex = doc?.index(for: page) ?? 0
        let typeStr = ann.type ?? ""
        let style: StudentMarkupStyle
        switch typeStr {
        case "Text": style = .note
        case "FreeText": style = .freeText
        case "Underline": style = .underline
        case "StrikeOut": style = .strikeOut
        case "Ink": style = .ink
        case "Stamp": style = .image
        case "Circle", "Square", "Line", "Polygon", "PolyLine": style = .shape
        default:
            if typeStr == "Highlight" { style = .highlight }
            else { style = .shape }
        }
        let rawColor = (style == .freeText) ? (ann.fontColor ?? ann.color) : ann.color
        let color = StudentHighlightColor.closest(to: rawColor)
        let rawContents = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let quoteText: String
        let noteText: String
        if style == .note || style == .freeText {
            quoteText = ""
            noteText = rawContents
        } else if style == .image {
            quoteText = ""
            noteText = rawContents.isEmpty ? "Edited / Inserted Figure" : rawContents
        } else if style == .ink || style == .shape {
            quoteText = ""
            noteText = rawContents.isEmpty ? (style == .ink ? "Drawing / Pen Mark" : "Shape Annotation") : rawContents
        } else {
            let pageSel = page.selection(for: ann.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            quoteText = pageSel ?? rawContents
            noteText = (rawContents == quoteText) ? "" : rawContents
        }
        return StudentAnnotationRecord(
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
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let pdfView = pdfView else { return nil }
        let localPoint = self.convert(point, from: superview)
        let target = CanvasHitResolver.resolve(at: localPoint, overlay: self, pdfView: pdfView)
        switch target {
        case .activeInlineEditor(let tv):
            return tv
        case .pdfLink:
            return nil
        case .none:
            if inlineTextView != nil || selectedTextAnnotation != nil || selectedTextLayerItemID != nil || selectedImageItemID != nil {
                return self
            }
            return nil
        case .figureHotspot(let spot, _), .readModeTextHotspot(let spot, _):
            if selectedImageItemID != spot.id {
                pdfView.hoveredHotspot = spot
            }
            return self
        default:
            return self
        }
    }

    // MARK: - Mouse Events
    public override func flagsChanged(with event: NSEvent) {
        // Loupe is explicitly toggled via backtick (`) or toolbar so holding Option (⌥) for
        // non-proportional corner resize, Option-scroll, or system shortcuts never freezes the UI.
        if isOptionKeyPressed {
            isOptionKeyPressed = false
            syncHardwareDragLayers()
            updateGPULoupe(at: nil)
            if let last = lastLoupeDirtyRect {
                self.setNeedsDisplay(last)
                lastLoupeDirtyRect = nil
            }
        }
        super.flagsChanged(with: event)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard let pdfView = pdfView else {
            super.mouseMoved(with: event)
            return
        }

        let loc = self.convert(event.locationInWindow, from: nil)
        currentMousePoint = loc

        if isOptionKeyPressed || isLoupeEnabled {
            NSCursor.crosshair.set()
            // When loupe is active, clear any lingering hotspot hover so no blue tint obscures inspection
            if pdfView.hoveredHotspot != nil {
                pdfView.hoveredHotspot = nil
                self.repaintWithHotspots()
            }
            if HardwareProfile.current.gpuLoupeEnabled {
                updateGPULoupe(at: loc)
            } else {
                let newLoupeRect = loupeDirtyRect(at: loc)
                if let last = lastLoupeDirtyRect {
                    self.setNeedsDisplay(last.union(newLoupeRect))
                } else {
                    self.setNeedsDisplay(newLoupeRect)
                }
                lastLoupeDirtyRect = newLoupeRect
            }
            return
        } else if lastLoupeDirtyRect != nil || isGPULoupeVisible {
            updateGPULoupe(at: nil)
            if let last = lastLoupeDirtyRect {
                self.setNeedsDisplay(last)
                lastLoupeDirtyRect = nil
            }
        }

        if pdfView.isSnipModeActive || pdfView.isAddNoteModeActive || pdfView.isMultiSelectModeActive {
            NSCursor.crosshair.set()
            return
        }

        if pdfView.isAddTextBoxModeActive {
            NSCursor.iBeam.set()
            return
        }

        let target = CanvasHitResolver.resolve(at: loc, overlay: self, pdfView: pdfView)

        func setHovered(_ newSpot: Hotspot?, on hoveredPage: PDFPage?) {
            let effectiveSpot: Hotspot? = (newSpot?.kind == .image && newSpot?.id == selectedImageItemID) ? nil : newSpot
            if let s = effectiveSpot, let p = hoveredPage, s.kind == .image, lastPrewarmedHoveredHotspotID != s.id {
                lastPrewarmedHoveredHotspotID = s.id
                pdfView.prewarmHoveredFigure(s, on: p)
            } else if effectiveSpot?.kind != .image {
                lastPrewarmedHoveredHotspotID = nil
            }
            if pdfView.hoveredHotspot?.id != effectiveSpot?.id {
                pdfView.hoveredHotspot = effectiveSpot
                self.repaintWithHotspots()
            }
        }

        switch target {
        case .activeInlineEditor:
            NSCursor.iBeam.set()
            return
        case .selectionActionBar:
            NSCursor.pointingHand.set()
            self.needsDisplay = true
            return
        case .selectedTextBoxHandle(let handle, _, _), .selectedImageHandle(let handle, _, _):
            cursorForResizeHandle(handle).set()
            return
        case .explicitToolMode:
            NSCursor.crosshair.set()
            return
        case .pdfLink:
            NSCursor.pointingHand.set()
            setHovered(nil, on: nil)
            return
        case .freeTextAnnotation, .committedTextLayer:
            NSCursor.iBeam.set()
            setHovered(nil, on: nil)
            return
        case .editableNativeText(_, _, let textSpot):
            NSCursor.iBeam.set()
            setHovered(pdfView.isTextHotspotsVisible ? textSpot : nil, on: nil)
            return
        case .figureItem(let item, let figPage, _, let matchingSpot):
            let spot = matchingSpot ?? item.hotspotRepresentation(on: figPage, pageIndex: pdfView.document?.index(for: figPage) ?? 0)
            NSCursor.openHand.set()
            setHovered(spot, on: figPage)
            return
        case .figureHotspot(let spot, let figPage):
            if pdfView.isImageEditModeActive || selectedImageItemID == spot.id {
                NSCursor.openHand.set()
            } else {
                NSCursor.pointingHand.set()
            }
            setHovered(spot, on: figPage)
            return
        case .stickyNoteAnnotation:
            if pdfView.isImageEditModeActive {
                NSCursor.openHand.set()
            } else {
                NSCursor.pointingHand.set()
            }
            setHovered(nil, on: nil)
            return
        case .otherInteractiveAnnotation:
            NSCursor.pointingHand.set()
            setHovered(nil, on: nil)
            return
        case .readModeTextHotspot(let spot, let textPage):
            NSCursor.pointingHand.set()
            setHovered(spot, on: textPage)
            return
        case .none:
            setHovered(nil, on: nil)
            NSCursor.arrow.set()
        }

        super.mouseMoved(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        guard let pdfView = pdfView else {
            super.mouseExited(with: event)
            return
        }
        isOptionKeyPressed = false
        currentMousePoint = nil
        updateGPULoupe(at: nil)
        if let last = lastLoupeDirtyRect {
            self.setNeedsDisplay(last)
            lastLoupeDirtyRect = nil
        }
        if pdfView.hoveredHotspot != nil {
            pdfView.hoveredHotspot = nil
            NSCursor.arrow.set()
        }
        self.repaintWithHotspots()
        super.mouseExited(with: event)
    }

    func cursorForResizeHandle(_ handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .middleLeft, .middleRight:
            return .resizeLeftRight
        case .topCenter, .bottomCenter:
            return .resizeUpDown
        default:
            return .crosshair
        }
    }

    internal func imageLayerItem(at overlayPoint: NSPoint) -> (item: ImageLayerItem, page: PDFPage, pageIndex: Int)? {
        guard let pdfView = pdfView, let doc = pdfView.document else { return nil }
        let viewport = visibleDocumentViewport()
        guard viewport.contains(overlayPoint) else { return nil }
        let mouseLocInPdf = self.convert(overlayPoint, to: pdfView)
        guard let page = pdfView.page(for: mouseLocInPdf, nearest: false) else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound,
              let store = PDFImageLayerStore.store(for: doc) else { return nil }
        let pagePt = pdfView.convert(mouseLocInPdf, to: page)
        guard let item = store.item(at: pagePt, on: page) else { return nil }
        return (item, page, pageIndex)
    }

    internal func textLayerItem(at overlayPoint: NSPoint) -> (item: TextLayerItem, page: PDFPage, pageIndex: Int)? {
        guard let pdfView = pdfView, let doc = pdfView.document else { return nil }
        let viewport = visibleDocumentViewport()
        guard viewport.contains(overlayPoint) else { return nil }
        let mouseLocInPdf = self.convert(overlayPoint, to: pdfView)
        guard let page = pdfView.page(for: mouseLocInPdf, nearest: false) else { return nil }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound,
              let store = PDFImageLayerStore.store(for: doc) else { return nil }
        let pagePt = pdfView.convert(mouseLocInPdf, to: page)
        guard let item = store.textItem(at: pagePt, on: page) else { return nil }
        return (item, page, pageIndex)
    }

    /// Stages `dragSpriteLayer` + `dragChromeLayer` immediately on `mouseDown` so the first
    /// `mouseDragged` pixel moves at 0 ms, while deferring the destructive `hiddenDuringDrag = true`
    /// tile rebuild until drag/resize movement actually begins.
    func prepareInteractivePress(
        for item: ImageLayerItem,
        on page: PDFPage,
        wasAlreadySelected: Bool,
        prePressState: (snapshot: PDFImageLayerLivePageRegistry.LivePageSnapshot, committedRevision: Int)?
    ) {
        pendingCommitSprite = nil
        preClickLivePageSnapshot = prePressState?.snapshot
        preClickCommittedRevision = prePressState?.committedRevision ?? 0
        dragCandidateWasAlreadySelected = wasAlreadySelected
        didMoveOrResizePastThreshold = false
        lastStagedCursorClosedHand = false
        var preview = item
        if let source = item.sourceHotspot, source.imageHitPaths != nil,
           !item.hasCustomImageReplacement, let image = item.cgImage,
           let clipped = NativePDFExtractor.shared.clippedDragPreview(image, for: item.hotspotRepresentation(on: page, pageIndex: item.pageIndex), on: page) {
            preview.cgImage = clipped
        }
        liveImagePreviewItem = preview
        liveImageDragRect = item.rect
        syncHardwareDragLayers()
        pdfView?.invalidateHotspotOverlays()
    }

    @discardableResult
    internal func selectAndPrepareImageHotspot(_ hotspot: Hotspot, on page: PDFPage) -> ImageLayerItem? {
        guard let pdfView = pdfView, let doc = pdfView.document, hotspot.kind == .image else { return nil }

        let chosenImg: NSImage?
        if hotspot.isVectorGraphic {
            chosenImg = pdfView.image(for: hotspot, on: page, forceRetinaCrop: true)
        } else {
            chosenImg = pdfView.image(for: hotspot, on: page, forceRetinaCrop: false)
                ?? pdfView.image(for: hotspot, on: page, forceRetinaCrop: true)
        }
        guard let extracted = chosenImg else { return nil }

        let store = PDFImageLayerStore.configureDocument(doc)
        guard let item = store.ensureItem(for: hotspot, on: page, extractedImage: extracted) else { return nil }
        selectImageLayerItem(item, on: page)
        invalidateLoupeCache()
        return item
    }

    public func copyMultiSelectedFigures(layout: Int = 0) {
        guard let pdfView = pdfView, multiSelectedHotspots.count >= 2 else { return }
        let items = multiSelectedHotspots
        let images = items.compactMap { pdfView.image(for: $0.hotspot, on: $0.page) }
        guard images.count >= 2 else { return }
        let count = images.count
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stitched: NSImage?
            switch layout {
            case 1: stitched = NativePDFExtractor.shared.stitchImagesVertically(images)
            case 2: stitched = NativePDFExtractor.shared.stitchImagesGrid(images)
            default: stitched = NativePDFExtractor.shared.stitchImagesHorizontally(images)
            }
            guard let finalImg = stitched else { return }
            DispatchQueue.main.async {
                NativePDFExtractor.shared.writeImageToPasteboard(finalImg, name: "stitched_figures_\(count)")
                if let countCb = self?.pdfView?.onStitchCopied {
                    countCb(count)
                } else {
                    self?.pdfView?.onCustomToast?("✓ Stitched \(count) figures to clipboard!")
                }
            }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        guard let pdfView = pdfView else {
            super.mouseDown(with: event)
            return
        }
        guard !isPresentingTextRefusalSheet else { return }

        self.window?.makeFirstResponder(self)

        let loc = self.convert(event.locationInWindow, from: nil)
        // Capture prior selection BEFORE any outside-click deselect clears it.
        let prevSelectedID = selectedImageItemID

        if let tv = inlineTextView, !tv.frame.contains(loc) {
            endInlineEditing(commit: true)
            if isPresentingTextRefusalSheet { return }
        }

        let isMultiModifier = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
        let resolved = CanvasHitResolver.resolve(at: loc, overlay: self, pdfView: pdfView)

        func clearActiveSelectionsIfNeeded() {
            if selectedTextAnnotation != nil || selectedTextLayerItemID != nil || selectedImageItemID != nil {
                selectedTextAnnotation = nil
                selectedTextAnnotationPage = nil
                clearTextLayerSelection()
                clearImageSelection()
                pdfView.onTextAnnotationDeselected?()
                self.repaintWithHotspots()
            }
        }

        switch resolved {
        case .activeInlineEditor:
            super.mouseDown(with: event)
            return

        case .selectionActionBar(let action):
            performSelectionBarAction(action)
            return

        case .selectedTextBoxHandle(let handle, let selAnn, let selPage):
            activeResizeHandle = handle
            resizeTargetAnnotation = selAnn
            resizeTargetPage = selPage
            resizeTargetImageItemID = nil
            resizeTargetImagePage = nil
            resizeInitialBounds = selAnn.bounds
            resizeInitialExplicitWidth = (selAnn as? NativeFreeTextAnnotation)?.explicitWidth
            resizeInitialFont = selAnn.font
            resizeStartLocation = loc
            return

        case .selectedImageHandle(let handle, let selImgItem, let selImgPage):
            let prePress = pdfView.document.flatMap { doc -> (snapshot: PDFImageLayerLivePageRegistry.LivePageSnapshot, committedRevision: Int)? in
                let pIdx = doc.index(for: selImgPage)
                guard pIdx != NSNotFound else { return nil }
                return PDFImageLayerStore.store(for: doc)?.capturePreDragLivePageState(onPage: pIdx)
            }
            activeResizeHandle = handle
            resizeTargetAnnotation = nil
            resizeTargetPage = nil
            resizeTargetImageItemID = selImgItem.id
            resizeTargetImagePage = selImgPage
            resizeInitialBounds = selImgItem.rect
            resizeInitialExplicitWidth = nil
            resizeInitialFont = nil
            resizeStartLocation = loc
            prepareInteractivePress(for: selImgItem, on: selImgPage, wasAlreadySelected: true, prePressState: prePress)
            return

        case .explicitToolMode:
            if pdfView.isSnipModeActive {
                pdfView.snipStartPoint = loc
                pdfView.currentSnipRect = NSRect(origin: loc, size: .zero)
                self.repaintWithHotspots()
                return
            }
            if pdfView.isAddNoteModeActive {
                let viewLoc = pdfView.convert(loc, from: self)
                if let page = pdfView.page(for: viewLoc, nearest: true),
                   let doc = pdfView.document {
                    let pagePoint = pdfView.convert(viewLoc, to: page)
                    let pageIndex = doc.index(for: page)
                    let note = PDFAnnotationEngine.shared.addStickyNote(
                        to: page,
                        pageIndex: pageIndex,
                        at: pagePoint,
                        color: pdfView.activeHighlightColor,
                        text: "",
                        undoManager: self.window?.undoManager
                    )
                    pdfView.isAddNoteModeActive = false
                    pdfView.onToolModeDeactivated?()
                    let record = StudentAnnotationRecord(
                        id: StudentAnnotationRecord.canonicalID(for: note, on: pageIndex),
                        pageIndex: pageIndex,
                        style: .note,
                        color: pdfView.activeHighlightColor,
                        selectedText: "",
                        noteText: "",
                        date: Date(),
                        rect: note.bounds,
                        annotation: note,
                        page: page
                    )
                    pdfView.onAnnotationSelected?(record)
                    pdfView.onAnnotationAdded?(record)
                    invalidateLoupeCache()
                    pdfView.forceRedrawAnnotations()
                }
                return
            }
            if pdfView.isAddTextBoxModeActive {
                let viewLoc = pdfView.convert(loc, from: self)
                if let page = pdfView.page(for: viewLoc, nearest: true),
                   let doc = pdfView.document {
                    let pagePoint = pdfView.convert(viewLoc, to: page)
                    let pageIndex = doc.index(for: page)
                    let box = PDFAnnotationEngine.shared.addFreeTextBox(
                        to: page,
                        pageIndex: pageIndex,
                        at: pagePoint,
                        color: pdfView.activeHighlightColor,
                        text: "",
                        allowEmpty: true,
                        fontSize: pdfView.activeFontSize,
                        fontColor: pdfView.activeTextColor,
                        isBold: pdfView.activeIsBold,
                        isItalic: pdfView.activeIsItalic,
                        alignment: pdfView.activeTextAlignment,
                        undoManager: self.window?.undoManager
                    )
                    pdfView.isAddTextBoxModeActive = false
                    pdfView.onToolModeDeactivated?()
                    invalidateLoupeCache()
                    startInlineEditing(for: box, on: page, clickPointInOverlay: nil, selectAllOnOpen: false)
                    pdfView.forceRedrawAnnotations()
                }
                return
            }
            if let (spot, page) = hotspot(at: loc), spot.kind == .image {
                dragCandidateHotspot = spot
                dragCandidatePage = page
                dragStartPoint = loc
                return
            }
            marqueeStartPoint = loc
            currentMarqueeRect = NSRect(origin: loc, size: .zero)
            self.repaintWithHotspots()
            return

        case .freeTextAnnotation(let ann, let page):
            clearImageSelection()
            if event.clickCount >= 2 {
                startInlineEditing(for: ann, on: page, clickPointInOverlay: loc, selectAllOnOpen: false)
                return
            }
            dragCandidateAnnotationWasAlreadySelected = (selectedTextAnnotation === ann)
            selectedTextAnnotation = ann
            selectedTextAnnotationPage = page
            dragCandidateAnnotation = ann
            dragCandidateAnnotationPage = page
            dragAnnotationStartLocation = loc
            dragAnnotationInitialBounds = ann.bounds
            isDraggingAnnotation = false
            self.repaintWithHotspots()
            let record = recordFor(annotation: ann, on: page)
            pdfView.onTextAnnotationSelected?(record)
            return

        case .stickyNoteAnnotation(let ann, let page):
            dragCandidateAnnotation = ann
            dragCandidateAnnotationPage = page
            dragAnnotationStartLocation = loc
            dragAnnotationInitialBounds = ann.bounds
            isDraggingAnnotation = false
            return

        case .otherInteractiveAnnotation(let ann, let page):
            dragCandidateAnnotation = ann
            dragCandidateAnnotationPage = page
            dragAnnotationStartLocation = loc
            dragAnnotationInitialBounds = ann.bounds
            isDraggingAnnotation = false
            return

        case .pdfLink(let linkAnn, _):
            if let action = linkAnn.action {
                pdfView.perform(action)
                return
            } else if let dest = linkAnn.destination {
                pdfView.go(to: dest)
                return
            } else if let url = linkAnn.url {
                NSWorkspace.shared.open(url)
                return
            }
            return

        case .committedTextLayer(let tItem, let tPage, _):
            clearImageSelection()
            selectedTextAnnotation = nil
            selectedTextAnnotationPage = nil
            pdfView.onTextAnnotationDeselected?()
            if event.clickCount >= 2 {
                startInlineEditing(forTextLayerItem: tItem, on: tPage, clickPointInOverlay: loc)
                return
            }
            dragTextLayerWasAlreadySelected = (selectedTextLayerItemID == tItem.id)
            selectedTextLayerItemID = tItem.id
            selectedTextLayerPage = tPage
            dragCandidateTextLayerID = tItem.id
            dragCandidateTextLayerPage = tPage
            dragTextLayerStartLocation = loc
            dragTextLayerInitialBounds = tItem.rect
            liveTextLayerDragDelta = .zero
            liveTextLayerPreviewItem = tItem
            isDraggingTextLayerItem = false
            self.repaintWithHotspots()
            return

        case .editableNativeText(let page, let pagePt, let textHotspot):
            clearActiveSelectionsIfNeeded()
            if !isMultiModifier {
                if let healedLine = CustomPDFView.healedVisualLineSelection(at: pagePt, on: page) {
                    pdfView.clearSelection()
                    beginInPlaceEditingOfPDFText(
                        rect: healedLine.rect,
                        text: healedLine.text,
                        on: page,
                        clickPointInOverlay: loc,
                        selection: healedLine.selection
                    )
                    return
                }
                if let spot = textHotspot {
                    let pageBounds = page.bounds(for: pdfView.displayBox)
                    let pdfRect = spot.pdfRect(in: pageBounds, rotation: page.rotation)
                    let cleaned = (spot.text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        beginInPlaceEditingOfPDFText(rect: pdfRect, text: cleaned, on: page, clickPointInOverlay: loc)
                        return
                    }
                }
            }

        case .figureItem(let item, let page, let pageIndex, let matchingHotspot):
            if isMultiModifier {
                if let spot = matchingHotspot {
                    dragCandidateHotspot = spot
                    dragCandidatePage = page
                    dragStartPoint = loc
                } else {
                    marqueeStartPoint = loc
                    currentMarqueeRect = NSRect(origin: loc, size: .zero)
                    self.repaintWithHotspots()
                }
                return
            }
            if pdfView.isImageEditModeActive || event.clickCount >= 2 || prevSelectedID == item.id {
                selectedTextAnnotation = nil
                selectedTextAnnotationPage = nil
                clearTextLayerSelection()
                pdfView.onTextAnnotationDeselected?()
                let wasAlreadySelected = (prevSelectedID == item.id)
                let prePress = pdfView.document.flatMap {
                    PDFImageLayerStore.store(for: $0)?.capturePreDragLivePageState(onPage: pageIndex)
                }
                selectImageLayerItem(item, on: page)
                dragCandidateImageItemID = item.id
                dragCandidateImagePage = page
                dragImageStartLocation = loc
                dragImageInitialBounds = item.rect
                isDraggingImageItem = false
                prepareInteractivePress(for: item, on: page, wasAlreadySelected: wasAlreadySelected, prePressState: prePress)
                return
            }
            if let spot = matchingHotspot {
                dragCandidateHotspot = spot
                dragCandidatePage = page
                dragStartPoint = loc
                return
            }

        case .figureHotspot(let spot, let page):
            // A read-mode double click arms this one picture for local editing.
            // Keep the next drag on the page even when global Edit Mode is off.
            if !isMultiModifier && (pdfView.isImageEditModeActive || event.clickCount >= 2 || prevSelectedID == spot.id) {
                selectedTextAnnotation = nil
                selectedTextAnnotationPage = nil
                clearTextLayerSelection()
                pdfView.onTextAnnotationDeselected?()
                let pageIdx = pdfView.document?.index(for: page) ?? NSNotFound
                let prePress = (pageIdx != NSNotFound) ? pdfView.document.flatMap {
                    PDFImageLayerStore.store(for: $0)?.capturePreDragLivePageState(onPage: pageIdx)
                } : nil
                if let item = selectAndPrepareImageHotspot(spot, on: page) {
                    dragCandidateImageItemID = item.id
                    dragCandidateImagePage = page
                    dragImageStartLocation = loc
                    dragImageInitialBounds = item.rect
                    isDraggingImageItem = false
                    prepareInteractivePress(
                        for: item,
                        on: page,
                        wasAlreadySelected: (prevSelectedID == item.id),
                        prePressState: prePress
                    )
                }
                return
            }
            clearActiveSelectionsIfNeeded()
            dragCandidateHotspot = spot
            dragCandidatePage = page
            dragStartPoint = loc
            return

        case .readModeTextHotspot(let spot, let page):
            if event.clickCount >= 2 {
                let pageBounds = page.bounds(for: pdfView.displayBox)
                let pdfRect = spot.pdfRect(in: pageBounds, rotation: page.rotation)
                let clickPagePt = pdfView.convert(self.convert(loc, to: pdfView), to: page)
                let alreadyRewritten = pdfView.document
                    .flatMap { PDFImageLayerStore.store(for: $0) }?
                    .hasConsumedOriginalText(at: clickPagePt, on: page) ?? false
                let text = (spot.text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !alreadyRewritten, !text.isEmpty {
                    beginInPlaceEditingOfPDFText(rect: pdfRect, text: text, on: page, clickPointInOverlay: loc)
                    return
                }
            }
            dragCandidateHotspot = spot
            dragCandidatePage = page
            dragStartPoint = loc
            return

        case .none:
            clearActiveSelectionsIfNeeded()
        }

        // Marquee multi-select start when in Multi-Select Mode or Shift-dragging empty canvas
        if pdfView.isMultiSelectModeActive || (event.modifierFlags.contains(.shift) && pdfView.currentSelection == nil) {
            marqueeStartPoint = loc
            currentMarqueeRect = NSRect(origin: loc, size: .zero)
            self.repaintWithHotspots()
            return
        }

        super.mouseDown(with: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let pdfView = pdfView else {
            super.mouseDragged(with: event)
            return
        }

        let loc = self.convert(event.locationInWindow, from: nil)
        currentMousePoint = loc

        if isOptionKeyPressed || isLoupeEnabled {
            if HardwareProfile.current.gpuLoupeEnabled {
                updateGPULoupe(at: loc)
            } else {
                let newLoupeRect = loupeDirtyRect(at: loc)
                if let last = lastLoupeDirtyRect {
                    self.setNeedsDisplay(last.union(newLoupeRect))
                } else {
                    self.setNeedsDisplay(newLoupeRect)
                }
                lastLoupeDirtyRect = newLoupeRect
            }
        }

        // 0. Handle live 8-handle resizing for Text Boxes and Image Layer Figures
        if let handle = activeResizeHandle, let itemID = resizeTargetImageItemID, let page = resizeTargetImagePage {
            applyLiveImageResize(handle: handle, itemID: itemID, on: page, toOverlayPoint: loc, event: event)
            return
        }
        if let handle = activeResizeHandle, let ann = resizeTargetAnnotation, let page = resizeTargetPage {
            applyLiveResize(handle: handle, annotation: ann, on: page, toOverlayPoint: loc, event: event)
            return
        }

        if pdfView.isSnipModeActive, let start = pdfView.snipStartPoint {
            pdfView.currentSnipRect = NSRect(
                x: min(start.x, loc.x),
                y: min(start.y, loc.y),
                width: abs(loc.x - start.x),
                height: abs(loc.y - start.y)
            )
            self.repaintWithHotspots()
            return
        }

        if let start = marqueeStartPoint {
            currentMarqueeRect = NSRect(
                x: min(start.x, loc.x),
                y: min(start.y, loc.y),
                width: abs(loc.x - start.x),
                height: abs(loc.y - start.y)
            )
            self.repaintWithHotspots()
            return
        }

        // Handle dragging/repositioning Image Layer figures on the slide (120fps sprite over empty live gap)
        if let itemID = dragCandidateImageItemID, let page = dragCandidateImagePage, let doc = pdfView.document {
            let dx = loc.x - dragImageStartLocation.x
            let dy = loc.y - dragImageStartLocation.y
            let crossedThreshold = dragCandidateWasAlreadySelected
                ? (dx != 0.0 || dy != 0.0)
                : (abs(dx) > 1.5 || abs(dy) > 1.5)
            if !isDraggingImageItem && crossedThreshold {
                isDraggingImageItem = true
                didMoveOrResizePastThreshold = true
                pendingCommitSprite = nil
                let pageIndex = doc.index(for: page)
                if pageIndex != NSNotFound, let store = PDFImageLayerStore.store(for: doc) {
                    if let currentItem = store.item(id: itemID, onPage: pageIndex) {
                        if !currentItem.hiddenDuringDrag && !(isLoupeEnabled || isOptionKeyPressed) {
                            store.setInteractiveDragHiddenInteractive(true, itemID: itemID, onPage: pageIndex)
                        }
                        if liveImagePreviewItem == nil {
                            liveImagePreviewItem = currentItem
                        }
                    }
                }
                if isLoupeEnabled || isOptionKeyPressed {
                    self.needsDisplay = true
                }
            }
            if isDraggingImageItem {
                if !lastStagedCursorClosedHand {
                    NSCursor.closedHand.set()
                    lastStagedCursorClosedHand = true
                }
                let startViewPoint = pdfView.convert(dragImageStartLocation, from: self)
                let curViewPoint = pdfView.convert(loc, from: self)

                // Support dragging figures across pages in Continuous Scroll mode!
                let isContinuousMode = (pdfView.displayMode == .singlePageContinuous || pdfView.displayMode == .twoUpContinuous)
                let hoveredPage = isContinuousMode ? pdfView.page(for: curViewPoint, nearest: false) : nil
                let targetPage = hoveredPage ?? page
                dragTargetImagePage = (targetPage !== page) ? targetPage : nil

                let hadSnapGuides = (activeSnapVerticalOverlayX != nil || activeSnapHorizontalOverlayY != nil)
                activeSnapVerticalOverlayX = nil
                activeSnapHorizontalOverlayY = nil

                let nextRect: CGRect
                if targetPage === page {
                    let startPagePoint = pdfView.convert(startViewPoint, to: page)
                    let curPagePoint = pdfView.convert(curViewPoint, to: page)

                    let deltaX = curPagePoint.x - startPagePoint.x
                    let deltaY = curPagePoint.y - startPagePoint.y

                    var newOriginX = dragImageInitialBounds.origin.x + deltaX
                    var newOriginY = dragImageInitialBounds.origin.y + deltaY

                    let pageBounds = page.bounds(for: .mediaBox)
                    let snapTol = 4.5 / max(0.25, pdfView.scaleFactor)
                    let midX = newOriginX + dragImageInitialBounds.width * 0.5
                    let midY = newOriginY + dragImageInitialBounds.height * 0.5
                    if abs(midX - pageBounds.midX) <= snapTol {
                        newOriginX = pageBounds.midX - dragImageInitialBounds.width * 0.5
                        let snapViewPt = pdfView.convert(NSPoint(x: pageBounds.midX, y: pageBounds.midY), from: page)
                        activeSnapVerticalOverlayX = self.convert(snapViewPt, from: pdfView).x
                    }
                    if abs(midY - pageBounds.midY) <= snapTol {
                        newOriginY = pageBounds.midY - dragImageInitialBounds.height * 0.5
                        let snapViewPt = pdfView.convert(NSPoint(x: pageBounds.midX, y: pageBounds.midY), from: page)
                        activeSnapHorizontalOverlayY = self.convert(snapViewPt, from: pdfView).y
                    }

                    let clampedX = min(pageBounds.maxX - dragImageInitialBounds.width, max(pageBounds.minX, newOriginX))
                    let clampedY = min(pageBounds.maxY - dragImageInitialBounds.height, max(pageBounds.minY, newOriginY))
                    nextRect = CGRect(origin: CGPoint(x: clampedX, y: clampedY), size: dragImageInitialBounds.size)
                } else {
                    // Preserve cursor's grab offset relative to the figure origin on the destination page
                    let startSrcPt = pdfView.convert(startViewPoint, to: page)
                    let grabOffsetX = startSrcPt.x - dragImageInitialBounds.origin.x
                    let grabOffsetY = startSrcPt.y - dragImageInitialBounds.origin.y
                    let curDstPt = pdfView.convert(curViewPoint, to: targetPage)
                    let dstBounds = targetPage.bounds(for: .mediaBox)
                    let rawX = curDstPt.x - grabOffsetX
                    let rawY = curDstPt.y - grabOffsetY
                    let clampedX = min(max(dstBounds.minX, dstBounds.maxX - dragImageInitialBounds.width), max(dstBounds.minX, rawX))
                    let clampedY = min(max(dstBounds.minY, dstBounds.maxY - dragImageInitialBounds.height), max(dstBounds.minY, rawY))
                    nextRect = CGRect(origin: CGPoint(x: clampedX, y: clampedY), size: dragImageInitialBounds.size)
                }

                liveImageDragRect = nextRect
                updateDragVisualsDuringInteraction(for: targetPage, rect: nextRect, hadSnapGuides: hadSnapGuides)
            }
            return
        }

        // Handle dragging/repositioning committed content-stream TextLayerItems transparently (zero white-out!)
        if let tID = dragCandidateTextLayerID, let page = dragCandidateTextLayerPage, let doc = pdfView.document {
            let dx = loc.x - dragTextLayerStartLocation.x
            let dy = loc.y - dragTextLayerStartLocation.y
            if !isDraggingTextLayerItem && (abs(dx) > 4.0 || abs(dy) > 4.0) {
                isDraggingTextLayerItem = true
                let pageIndex = doc.index(for: page)
                if pageIndex != NSNotFound,
                   let store = PDFImageLayerStore.store(for: doc),
                   let hiddenItem = store.beginReeditingTextItem(id: tID, onPage: pageIndex) {
                    liveTextLayerPreviewItem = hiddenItem
                    pdfView.invalidateRenderedPage(at: pageIndex)
                }
            }
            if isDraggingTextLayerItem {
                NSCursor.closedHand.set()
                let startViewPoint = pdfView.convert(dragTextLayerStartLocation, from: self)
                let curViewPoint = pdfView.convert(loc, from: self)
                let startPagePoint = pdfView.convert(startViewPoint, to: page)
                let curPagePoint = pdfView.convert(curViewPoint, to: page)
                let pageBounds = page.bounds(for: .mediaBox)
                let rawDx = curPagePoint.x - startPagePoint.x
                let rawDy = curPagePoint.y - startPagePoint.y
                let clampedX = min(pageBounds.maxX - dragTextLayerInitialBounds.width, max(pageBounds.minX, dragTextLayerInitialBounds.minX + rawDx))
                let clampedY = min(pageBounds.maxY - dragTextLayerInitialBounds.height, max(pageBounds.minY, dragTextLayerInitialBounds.minY + rawDy))
                liveTextLayerDragDelta = CGPoint(
                    x: clampedX - dragTextLayerInitialBounds.minX,
                    y: clampedY - dragTextLayerInitialBounds.minY
                )
                self.needsDisplay = true
                return
            }
        }

        // Handle dragging/repositioning annotations on the slide
        if let ann = dragCandidateAnnotation, let page = dragCandidateAnnotationPage {
            let dx = loc.x - dragAnnotationStartLocation.x
            let dy = loc.y - dragAnnotationStartLocation.y
            if !isDraggingAnnotation && (abs(dx) > 3.0 || abs(dy) > 3.0) {
                isDraggingAnnotation = true
            }
            if isDraggingAnnotation {
                NSCursor.closedHand.set()
                let startViewPoint = pdfView.convert(dragAnnotationStartLocation, from: self)
                let curViewPoint = pdfView.convert(loc, from: self)
                let startPagePoint = pdfView.convert(startViewPoint, to: page)
                let curPagePoint = pdfView.convert(curViewPoint, to: page)
                
                let deltaX = curPagePoint.x - startPagePoint.x
                let deltaY = curPagePoint.y - startPagePoint.y
                
                let newOriginX = dragAnnotationInitialBounds.origin.x + deltaX
                let newOriginY = dragAnnotationInitialBounds.origin.y + deltaY
                
                let pageBounds = page.bounds(for: .mediaBox)
                activeSnapVerticalOverlayX = nil
                activeSnapHorizontalOverlayY = nil

                let clampedX = min(pageBounds.maxX - dragAnnotationInitialBounds.width, max(pageBounds.minX, newOriginX))
                let clampedY = min(pageBounds.maxY - dragAnnotationInitialBounds.height, max(pageBounds.minY, newOriginY))
                let candidateBounds = CGRect(origin: CGPoint(x: clampedX, y: clampedY), size: dragAnnotationInitialBounds.size)

                ann.bounds = candidateBounds
                pdfView.forceRedrawAnnotations()
                self.repaintWithHotspots()
                return
            }
        }

        if let hotspot = dragCandidateHotspot, let page = dragCandidatePage, let start = dragStartPoint {
            let dist = hypot(loc.x - start.x, loc.y - start.y)
            let isMultiIntent = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command) || pdfView.isMultiSelectModeActive
            if isMultiIntent {
                // Prevent slight trackpad jitter from cancelling Shift/Cmd multi-select clicks into single drags!
                if dist > 14.0 && (event.modifierFlags.contains(.shift) || pdfView.isMultiSelectModeActive) {
                    dragCandidateHotspot = nil
                    dragCandidatePage = nil
                    dragStartPoint = nil
                    marqueeStartPoint = start
                    currentMarqueeRect = NSRect(
                        x: min(start.x, loc.x),
                        y: min(start.y, loc.y),
                        width: abs(loc.x - start.x),
                        height: abs(loc.y - start.y)
                    )
                    self.repaintWithHotspots()
                }
                return
            }
            if dist > 14.0 {
                dragCandidateHotspot = nil
                dragCandidatePage = nil
                dragStartPoint = nil
                startDragging(hotspot: hotspot, on: page, event: event)
                return
            }
        }

        super.mouseDragged(with: event)
    }

    func applyLiveResize(handle: ResizeHandle, annotation ann: PDFAnnotation, on page: PDFPage, toOverlayPoint loc: NSPoint, event: NSEvent) {
        guard let pdfView = pdfView else { return }
        let pageBounds = page.bounds(for: .mediaBox)

        let initViewRect = pdfView.convert(resizeInitialBounds, from: page)
        let initOverlayRect = self.convert(initViewRect, from: pdfView)
        let dx = loc.x - resizeStartLocation.x

        if ann.type == "FreeText" {
            let optionHeld = event.modifierFlags.contains(.option)
            if optionHeld && handle.isCorner {
                let rawW = handle.isRight ? (initOverlayRect.width + dx) : (initOverlayRect.width - dx)
                let scaleFactor = max(0.35, min(4.0, rawW / max(16.0, initOverlayRect.width)))
                let baseSize = resizeInitialFont?.pointSize ?? 14.0
                let newPointSize = max(8.0, min(96.0, (baseSize * scaleFactor).rounded()))
                let updatedFont = PDFAnnotationEngine.makeFont(
                    baseFont: resizeInitialFont,
                    size: newPointSize,
                    isBold: resizeInitialFont?.fontDescriptor.symbolicTraits.contains(.bold) ?? false,
                    isItalic: resizeInitialFont?.fontDescriptor.symbolicTraits.contains(.italic) ?? false
                )
                ann.font = updatedFont
                let scaledExplicit = resizeInitialExplicitWidth.map { max(32.0, min(pageBounds.width - 16.0, $0 * scaleFactor)) }
                (ann as? NativeFreeTextAnnotation)?.explicitWidth = scaledExplicit
                let newSize = PDFAnnotationEngine.calculateFreeTextSize(
                    for: ann.contents ?? "",
                    font: updatedFont,
                    minWidth: 24.0,
                    maxWidth: pageBounds.width - 16.0,
                    fixedWidth: scaledExplicit
                )
                let originX = handle.isLeft ? max(pageBounds.minX + 4, resizeInitialBounds.maxX - newSize.width) : resizeInitialBounds.minX
                let originY = handle.isTop ? resizeInitialBounds.minY : max(pageBounds.minY + 4, resizeInitialBounds.maxY - newSize.height)
                ann.bounds = CGRect(x: originX, y: originY, width: newSize.width, height: newSize.height)
            } else {
                let rawOverlayW: CGFloat
                if handle.isRight {
                    rawOverlayW = initOverlayRect.width + dx
                } else if handle.isLeft {
                    rawOverlayW = initOverlayRect.width - dx
                } else {
                    rawOverlayW = initOverlayRect.width
                }
                let rawPageW = rawOverlayW / max(0.05, pdfView.scaleFactor)
                let targetPageW = max(32.0, min(pageBounds.width - 16.0, rawPageW))
                let font = ann.font ?? NSFont.systemFont(ofSize: 14.0)
                if let native = ann as? NativeFreeTextAnnotation {
                    native.explicitWidth = targetPageW
                }
                let wrappedSize = PDFAnnotationEngine.calculateFreeTextSize(
                    for: ann.contents ?? "",
                    font: font,
                    minWidth: 32.0,
                    maxWidth: pageBounds.width - 16.0,
                    fixedWidth: targetPageW
                )
                let originX: CGFloat
                if handle.isLeft {
                    originX = max(pageBounds.minX + 4.0, resizeInitialBounds.maxX - wrappedSize.width)
                } else {
                    originX = min(max(pageBounds.minX + 4.0, resizeInitialBounds.minX), max(pageBounds.minX + 4.0, pageBounds.maxX - wrappedSize.width - 4.0))
                }
                let originY = max(pageBounds.minY + 4.0, resizeInitialBounds.maxY - wrappedSize.height)
                ann.bounds = CGRect(x: originX, y: originY, width: wrappedSize.width, height: wrappedSize.height)
            }
            pdfView.forceRedrawAnnotations()
            self.repaintWithHotspots()
            return
        }

        let targetPageRect = resizedBoxPageRect(handle: handle, on: page, toOverlayPoint: loc, event: event)
        ann.bounds = targetPageRect
        pdfView.forceRedrawAnnotations()
        self.repaintWithHotspots()
    }

    func applyLiveImageResize(handle: ResizeHandle, itemID: UUID, on page: PDFPage, toOverlayPoint loc: NSPoint, event: NSEvent) {
        guard let pdfView = pdfView, let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        let hadSnapGuides = (activeSnapVerticalOverlayX != nil || activeSnapHorizontalOverlayY != nil)
        activeSnapVerticalOverlayX = nil
        activeSnapHorizontalOverlayY = nil
        didMoveOrResizePastThreshold = true

        if pageIndex != NSNotFound,
           let store = PDFImageLayerStore.store(for: doc),
           let current = store.item(id: itemID, onPage: pageIndex) {
            if !current.hiddenDuringDrag && !(isLoupeEnabled || isOptionKeyPressed) {
                pendingCommitSprite = nil
                store.setInteractiveDragHiddenInteractive(true, itemID: itemID, onPage: pageIndex)
            }
            if liveImagePreviewItem == nil {
                liveImagePreviewItem = current
            }
        }
        let nextRect = resizedBoxPageRect(handle: handle, on: page, toOverlayPoint: loc, event: event)
        liveImageDragRect = nextRect
        updateDragVisualsDuringInteraction(for: page, rect: nextRect, hadSnapGuides: hadSnapGuides)
    }

    func updateDragVisualsDuringInteraction(for page: PDFPage, rect: CGRect, hadSnapGuides: Bool) {
        guard let pdfView = pdfView else { return }
        if !(isLoupeEnabled || isOptionKeyPressed) {
            syncHardwareDragLayers()
            return
        }
        syncHardwareDragLayers()
        let viewRect = pdfView.convert(rect, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView).insetBy(dx: -16, dy: -16)
        if hadSnapGuides || activeSnapVerticalOverlayX != nil || activeSnapHorizontalOverlayY != nil {
            self.setNeedsDisplay(bounds)
        } else if let prev = lastSoftwareDragDirtyRect {
            self.setNeedsDisplay(prev.union(overlayRect))
        } else {
            self.setNeedsDisplay(overlayRect)
        }
        lastSoftwareDragDirtyRect = overlayRect
    }

    func finalizeImageDragOrResize(
        itemID: UUID,
        on page: PDFPage,
        initialBounds: CGRect,
        finalBounds: CGRect,
        didMutateBounds: Bool
    ) {
        let capturedPreClickSnapshot = preClickLivePageSnapshot
        let capturedPreClickRevision = preClickCommittedRevision
        let capturedTransferDestPage = dragTargetImagePage

        dragCandidateImageItemID = nil
        dragCandidateImagePage = nil
        dragTargetImagePage = nil
        dragCandidateWasAlreadySelected = false
        didMoveOrResizePastThreshold = false
        isDraggingImageItem = false
        activeResizeHandle = nil
        resizeTargetImageItemID = nil
        resizeTargetImagePage = nil
        preClickLivePageSnapshot = nil
        preClickCommittedRevision = 0
        lastStagedCursorClosedHand = false
        activeSnapVerticalOverlayX = nil
        activeSnapHorizontalOverlayY = nil
        lastSoftwareDragDirtyRect = nil

        guard let pdfView = pdfView, let doc = pdfView.document else {
            pendingCommitSprite = nil
            liveImageDragRect = nil
            liveImagePreviewItem = nil
            syncHardwareDragLayers()
            self.repaintWithHotspots()
            return
        }

        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else {
            pendingCommitSprite = nil
            liveImageDragRect = nil
            liveImagePreviewItem = nil
            syncHardwareDragLayers()
            self.repaintWithHotspots()
            return
        }

        let store = PDFImageLayerStore.configureDocument(doc)

        // Cross-page drop in Continuous Scroll mode: atomically move figure from source page to destination page!
        if didMutateBounds,
           let destPage = capturedTransferDestPage,
           destPage !== page {
            let destPageIndex = doc.index(for: destPage)
            if destPageIndex != NSNotFound,
               let transferred = store.transferItem(
                id: itemID,
                fromPage: pageIndex,
                toPage: destPageIndex,
                targetRect: finalBounds,
                undoManager: self.window?.undoManager
               ) {
                pendingCommitSprite = nil
                liveImageDragRect = nil
                liveImagePreviewItem = nil
                selectImageLayerItem(transferred, on: destPage)
                syncHardwareDragLayers()
                pdfView.invalidateRenderedPage(at: pageIndex)
                pdfView.invalidateRenderedPage(at: destPageIndex)
                invalidateLoupeCache()
                self.repaintWithHotspots()
                pdfView.onCustomToast?("✓ Moved figure to Page \(destPageIndex + 1) (⌘Z to undo)")
                return
            }
        }

        let didChange = didMutateBounds && finalBounds != initialBounds

        if !didChange {
            let needsHandoff = store.restoreAfterNoOpClick(
                itemID: itemID,
                onPage: pageIndex,
                preClickSnapshot: capturedPreClickSnapshot,
                expectedCommittedRevision: capturedPreClickRevision
            )
            if needsHandoff, let previewItem = liveImagePreviewItem ?? store.item(id: itemID, onPage: pageIndex) {
                let targetToken = NativePDFPage.currentRenderToken(for: page)
                let restoreDirtyRect = initialBounds.insetBy(dx: -8, dy: -8)
                pendingCommitSprite = PendingCommitSprite(
                    itemID: itemID,
                    item: previewItem,
                    page: page,
                    rect: initialBounds,
                    targetToken: targetToken
                )
                liveImagePreviewItem = previewItem
                liveImageDragRect = initialBounds
                syncHardwareDragLayers()
                pdfView.invalidateRenderedPage(at: pageIndex, dirtyPageRect: restoreDirtyRect) { [weak self] in
                    guard let self,
                          self.pendingCommitSprite?.itemID == itemID,
                          self.pendingCommitSprite?.targetToken == targetToken else { return }
                    self.clearPendingCommitSpriteAndRefreshRestingSelection()
                }
            } else {
                pendingCommitSprite = nil
                liveImageDragRect = nil
                liveImagePreviewItem = nil
                syncHardwareDragLayers()
                self.repaintWithHotspots()
            }
            return
        }

        if let previewItem = liveImagePreviewItem ?? store.item(id: itemID, onPage: pageIndex) {
            pendingCommitSprite = PendingCommitSprite(
                itemID: itemID,
                item: previewItem,
                page: page,
                rect: finalBounds,
                targetToken: Int.max
            )
            liveImagePreviewItem = previewItem
            liveImageDragRect = finalBounds
            syncHardwareDragLayers()
        } else {
            pendingCommitSprite = nil
            liveImageDragRect = nil
            liveImagePreviewItem = nil
            syncHardwareDragLayers()
        }

        let commitDirtyRect = initialBounds.union(finalBounds).insetBy(dx: -8, dy: -8)
        store.commitMoveOrResizeInteractive(
            itemID: itemID,
            onPage: pageIndex,
            from: initialBounds,
            to: finalBounds,
            undoManager: self.window?.undoManager
        ) { [weak self, weak pdfView, weak page] in
            guard let self, let pdfView, let page,
                  self.pendingCommitSprite?.itemID == itemID,
                  self.pendingCommitSprite?.rect == finalBounds else { return }
            let targetToken = NativePDFPage.currentRenderToken(for: page)
            self.pendingCommitSprite?.targetToken = targetToken
            pdfView.invalidateRenderedPage(at: pageIndex, dirtyPageRect: commitDirtyRect) { [weak self] in
                guard let self,
                      self.pendingCommitSprite?.itemID == itemID,
                      self.pendingCommitSprite?.targetToken == targetToken else { return }
                self.clearPendingCommitSpriteAndRefreshRestingSelection()
            }
        }
        invalidateLoupeCache()
    }

    func resizedBoxPageRect(handle: ResizeHandle, on page: PDFPage, toOverlayPoint loc: NSPoint, event: NSEvent) -> CGRect {
        guard let pdfView = pdfView else { return resizeInitialBounds }
        let pageBounds = page.bounds(for: .mediaBox)
        let initViewRect = pdfView.convert(resizeInitialBounds, from: page)
        let initOverlayRect = self.convert(initViewRect, from: pdfView)
        let dx = loc.x - resizeStartLocation.x
        let dy = loc.y - resizeStartLocation.y

        var newMinX = initOverlayRect.minX
        var newMaxX = initOverlayRect.maxX
        var newMinY = initOverlayRect.minY
        var newMaxY = initOverlayRect.maxY

        if handle.isLeft { newMinX = min(initOverlayRect.maxX - 16.0, initOverlayRect.minX + dx) }
        if handle.isRight { newMaxX = max(initOverlayRect.minX + 16.0, initOverlayRect.maxX + dx) }
        if handle.isBottom { newMinY = min(initOverlayRect.maxY - 16.0, initOverlayRect.minY + dy) }
        if handle.isTop { newMaxY = max(initOverlayRect.minY + 16.0, initOverlayRect.maxY + dy) }

        var newOverlayW = max(16.0, newMaxX - newMinX)
        var newOverlayH = max(16.0, newMaxY - newMinY)

        if handle.isCorner && !event.modifierFlags.contains(.option) {
            let aspect = max(0.05, initOverlayRect.width / max(1.0, initOverlayRect.height))
            if abs(newOverlayW - initOverlayRect.width) >= abs(newOverlayH - initOverlayRect.height) * aspect {
                newOverlayH = max(16.0, newOverlayW / aspect)
            } else {
                newOverlayW = max(16.0, newOverlayH * aspect)
            }
            if handle.isLeft { newMinX = initOverlayRect.maxX - newOverlayW } else { newMaxX = initOverlayRect.minX + newOverlayW }
            if handle.isBottom { newMinY = initOverlayRect.maxY - newOverlayH } else { newMaxY = initOverlayRect.minY + newOverlayH }
        }

        let targetOverlayRect = NSRect(x: newMinX, y: newMinY, width: newOverlayW, height: newOverlayH)
        let targetViewRect = self.convert(targetOverlayRect, to: pdfView)
        let targetPageRect = pdfView.convert(targetViewRect, to: page).standardized
        let inter = targetPageRect.intersection(pageBounds)
        if !inter.isNull && inter.width >= 12.0 && inter.height >= 12.0 {
            return inter
        }
        return targetPageRect
    }

    public override func mouseUp(with event: NSEvent) {
        guard let pdfView = pdfView else {
            super.mouseUp(with: event)
            return
        }

        let loc = self.convert(event.locationInWindow, from: nil)

        // 0. Finalize 8-handle resize with Undo/Redo
        if let _ = activeResizeHandle, let itemID = resizeTargetImageItemID, let page = resizeTargetImagePage {
            let oldBounds = resizeInitialBounds
            let didResize = (didMoveOrResizePastThreshold && liveImageDragRect != nil && pendingCommitSprite?.itemID != itemID)
            let newBounds = didResize ? (liveImageDragRect ?? oldBounds) : oldBounds
            finalizeImageDragOrResize(
                itemID: itemID,
                on: page,
                initialBounds: oldBounds,
                finalBounds: newBounds,
                didMutateBounds: didResize
            )
            return
        }

        if let _ = activeResizeHandle, let ann = resizeTargetAnnotation, let page = resizeTargetPage {
            let oldBounds = resizeInitialBounds
            let newBounds = ann.bounds
            let oldEW = resizeInitialExplicitWidth
            let newEW = (ann as? NativeFreeTextAnnotation)?.explicitWidth
            let oldF = resizeInitialFont
            let newF = ann.font

            activeResizeHandle = nil
            resizeTargetAnnotation = nil
            resizeTargetPage = nil
            resizeInitialExplicitWidth = nil
            resizeInitialFont = nil

            if newBounds != oldBounds || newEW != oldEW || newF != oldF {
                PDFAnnotationEngine.shared.moveOrResizeAnnotation(
                    ann,
                    from: oldBounds,
                    to: newBounds,
                    oldExplicitWidth: oldEW,
                    newExplicitWidth: newEW,
                    oldFont: oldF,
                    newFont: newF,
                    on: page,
                    undoManager: self.window?.undoManager
                )
                invalidateLoupeCache()
                pdfView.onAnnotationAdded?(recordFor(annotation: ann, on: page))
            }
            pdfView.forceRedrawAnnotations()
            self.repaintWithHotspots()
            return
        }

        // 0.5. Finalize Marquee Multi-Select box
        if let marqueeRect = currentMarqueeRect {
            marqueeStartPoint = nil
            currentMarqueeRect = nil
            if marqueeRect.width > 8 && marqueeRect.height > 8, let doc = pdfView.document {
                var addedCount = 0
                var picked: [(hotspot: Hotspot, page: PDFPage)] = []
                for page in pdfView.visiblePages {
                    let pageIndex = doc.index(for: page)
                    guard pageIndex != NSNotFound else { continue }
                    let pageBounds = page.bounds(for: pdfView.displayBox)
                    let spots = pdfView.activeImageHotspots(on: page, pageIndex: pageIndex)
                    for spot in spots {
                        let pdfRect = spot.pdfRect(in: pageBounds, rotation: page.rotation)
                        let viewRect = pdfView.convert(pdfRect, from: page)
                        let overlayRect = self.convert(viewRect, from: pdfView)
                        if overlayRect.intersects(marqueeRect) {
                            picked.append((spot, page))
                        }
                    }
                }
                // Sort picked hotspots top-to-bottom, left-to-right for natural reading order
                picked.sort {
                    if abs($0.hotspot.y - $1.hotspot.y) > 0.03 { return $0.hotspot.y < $1.hotspot.y }
                    return $0.hotspot.x < $1.hotspot.x
                }
                if !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.command) {
                    multiSelectedHotspots.removeAll()
                }
                for item in picked {
                    if !multiSelectedHotspots.contains(where: { $0.hotspot.id == item.hotspot.id }) {
                        multiSelectedHotspots.append(item)
                        addedCount += 1
                    }
                }
                notifyMultiSelectionChanged()
                if addedCount > 0 {
                    pdfView.onCustomToast?("✓ Selected \(multiSelectedHotspots.count) figures — choose layout in shelf or press ⌘C")
                }
            }
            self.repaintWithHotspots()
            return
        }

        if pdfView.isSnipModeActive, let rect = pdfView.currentSnipRect {
            var didCopySnip = false
            if rect.width > 8 && rect.height > 8 {
                let viewRect = pdfView.convert(rect, from: self)
                let center = NSPoint(x: viewRect.midX, y: viewRect.midY)
                if let page = pdfView.page(for: center, nearest: true) {
                    let p1 = pdfView.convert(NSPoint(x: viewRect.minX, y: viewRect.minY), to: page)
                    let p2 = pdfView.convert(NSPoint(x: viewRect.maxX, y: viewRect.maxY), to: page)
                    let rawCropRect = CGRect(
                        x: min(p1.x, p2.x),
                        y: min(p1.y, p2.y),
                        width: abs(p2.x - p1.x),
                        height: abs(p2.y - p1.y)
                    )
                    let pageCropRect = rawCropRect.intersection(page.bounds(for: .mediaBox)).standardized
                    if !pageCropRect.isNull && pageCropRect.width >= 2 && pageCropRect.height >= 2 {
                        let backingScale = self.window?.backingScaleFactor ?? 2.0
                        pdfView.cropAndCopy(
                            page: page,
                            cropRect: pageCropRect,
                            viewportScale: pdfView.scaleFactor * backingScale
                        )
                        didCopySnip = true
                    }
                }
            } else if let (spot, page) = hotspot(at: loc), spot.kind == .image {
                // Clicking directly on a figure while Snip Mode is active copies that figure seamlessly
                triggerHotspotCopy(spot, on: page)
            } else {
                pdfView.onCustomToast?("No figure here. Press S and drag around the area.")
            }
            pdfView.snipStartPoint = nil
            pdfView.currentSnipRect = nil
            pdfView.isSnipModeActive = false
            if !didCopySnip {
                pdfView.onToolModeDeactivated?()
            }
            self.repaintWithHotspots()
            return
        }

        pdfView.snipStartPoint = nil
        pdfView.currentSnipRect = nil

        // Finalize Image Layer figure drag or click selection
        if let itemID = dragCandidateImageItemID, let page = dragCandidateImagePage {
            let wasDragging = isDraggingImageItem
            let initialBounds = dragImageInitialBounds
            let finalBounds = wasDragging ? (liveImageDragRect ?? initialBounds) : initialBounds
            finalizeImageDragOrResize(
                itemID: itemID,
                on: page,
                initialBounds: initialBounds,
                finalBounds: finalBounds,
                didMutateBounds: wasDragging
            )
            return
        }

        // Finalize content-stream TextLayerItem drag or direct click-to-type
        if let tID = dragCandidateTextLayerID, let page = dragCandidateTextLayerPage {
            let wasDragging = isDraggingTextLayerItem
            let delta = liveTextLayerDragDelta
            dragCandidateTextLayerID = nil
            dragCandidateTextLayerPage = nil
            dragTextLayerWasAlreadySelected = false
            isDraggingTextLayerItem = false
            liveTextLayerDragDelta = .zero
            liveTextLayerPreviewItem = nil

            if let doc = pdfView.document {
                let pageIndex = doc.index(for: page)
                if pageIndex != NSNotFound, let store = PDFImageLayerStore.store(for: doc) {
                    if wasDragging && (abs(delta.x) > 0.2 || abs(delta.y) > 0.2) {
                        store.moveTextItem(
                            id: tID,
                            onPage: pageIndex,
                            deltaX: delta.x,
                            deltaY: delta.y,
                            undoManager: self.window?.undoManager
                        )
                        pdfView.invalidateRenderedPage(at: pageIndex)
                        invalidateLoupeCache()
                        self.repaintWithHotspots()
                        return
                    } else if wasDragging {
                        store.cancelOrRestoreUnchangedTextEdit(id: tID, onPage: pageIndex)
                        pdfView.invalidateRenderedPage(at: pageIndex)
                        self.repaintWithHotspots()
                        return
                    } else if let current = store.textItem(id: tID, onPage: pageIndex) {
                        // Direct click on edited slide text places the caret right where you clicked!
                        startInlineEditing(forTextLayerItem: current, on: page, clickPointInOverlay: loc)
                        return
                    }
                }
            }
            self.repaintWithHotspots()
            return
        }

        // Finalize annotation dragging or click selection
        if let ann = dragCandidateAnnotation, let page = dragCandidateAnnotationPage {
            let wasDragging = isDraggingAnnotation
            let wasAlreadySelected = dragCandidateAnnotationWasAlreadySelected
            let initialBounds = dragAnnotationInitialBounds
            let finalBounds = ann.bounds
            dragCandidateAnnotation = nil
            dragCandidateAnnotationPage = nil
            dragCandidateAnnotationWasAlreadySelected = false
            isDraggingAnnotation = false
            activeSnapVerticalOverlayX = nil
            activeSnapHorizontalOverlayY = nil
            
            if wasDragging && finalBounds != initialBounds {
                PDFAnnotationEngine.shared.moveOrResizeAnnotation(
                    ann,
                    from: initialBounds,
                    to: finalBounds,
                    oldExplicitWidth: (ann as? NativeFreeTextAnnotation)?.explicitWidth,
                    newExplicitWidth: (ann as? NativeFreeTextAnnotation)?.explicitWidth,
                    on: page,
                    undoManager: self.window?.undoManager
                )
                invalidateLoupeCache()
                let record = recordFor(annotation: ann, on: page)
                pdfView.onAnnotationAdded?(record)
                pdfView.forceRedrawAnnotations()
            } else if !wasDragging {
                if ann.type == "FreeText" && wasAlreadySelected {
                    // Single click on an already-selected text box enters natural caret editing right where you clicked!
                    startInlineEditing(for: ann, on: page, clickPointInOverlay: loc, selectAllOnOpen: false)
                    return
                }
                let record = recordFor(annotation: ann, on: page)
                if record.style != .freeText && record.style != .image && (record.style == .note || record.style == .ink || record.style == .shape || !record.noteText.isEmpty) {
                    pdfView.onAnnotationSelected?(record)
                }
            }
            self.repaintWithHotspots()
            return
        }

        if let hotspot = dragCandidateHotspot, let page = dragCandidatePage {
            dragCandidateHotspot = nil
            dragCandidatePage = nil
            dragStartPoint = nil

            let isMultiClick = (event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command) || pdfView.isMultiSelectModeActive) && hotspot.kind == .image
            if isMultiClick {
                // Unified Multi-Select & Figure Shelf toggle (Purple #1, #2... badges synced with bottom shelf)
                if let existingIndex = multiSelectedHotspots.firstIndex(where: { $0.hotspot.id == hotspot.id }) {
                    multiSelectedHotspots.remove(at: existingIndex)
                } else {
                    multiSelectedHotspots.append((hotspot, page))
                }
                notifyMultiSelectionChanged()
                self.repaintWithHotspots()

                if event.modifierFlags.contains(.shift) && multiSelectedHotspots.count >= 2 {
                    copyMultiSelectedFigures(layout: 0)
                }
                return
            } else {
                if !multiSelectedHotspots.isEmpty {
                    multiSelectedHotspots.removeAll()
                    notifyMultiSelectionChanged()
                    self.repaintWithHotspots()
                }
                // Copy on a bare click belongs to reading, not to editing. In Edit Mode a click
                // means edit, and a press that reached here was one the editing paths declined —
                // silently replacing the clipboard was never what the reader asked for. The Copy
                // chip, ⌘C and the context menu still copy, in every mode.
                if !pdfView.isImageEditModeActive && !pdfView.isAddTextBoxModeActive {
                    triggerHotspotCopy(hotspot, on: page)
                }
                return
            }
        }

        if !multiSelectedHotspots.isEmpty && !event.modifierFlags.contains(.shift) && !pdfView.isMultiSelectModeActive {
            multiSelectedHotspots.removeAll()
            notifyMultiSelectionChanged()
            self.repaintWithHotspots()
        }

        super.mouseUp(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { // Delete or Backspace
            if selectedTextAnnotation != nil || selectedTextLayerItemID != nil || selectedImageItemID != nil {
                deleteSelectedAnnotation()
                return
            }
        }
        if (event.keyCode == 36 && multiSelectedHotspots.count >= 2) ||
           (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "c") {
            if copyCurrentSelectionOrFigures() {
                return
            }
        }
        if event.keyCode == 53 { // Escape
            // Escape means "leave it as it was" everywhere else — in the text view itself and in
            // the window's handler — so it cancels here too rather than quietly saving.
            if inlineTextView != nil {
                endInlineEditing(commit: false)
                return
            }
            if selectedTextAnnotation != nil || selectedTextLayerItemID != nil || selectedImageItemID != nil {
                selectedTextAnnotation = nil
                selectedTextAnnotationPage = nil
                clearTextLayerSelection()
                clearImageSelection()
                pdfView?.onTextAnnotationDeselected?()
                self.repaintWithHotspots()
                return
            }
            if !multiSelectedHotspots.isEmpty {
                multiSelectedHotspots.removeAll()
                notifyMultiSelectionChanged()
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isImageEditModeActive {
                pv.isImageEditModeActive = false
                pv.onEditModeDismissed?()
                pv.onToolModeDeactivated?()
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isMultiSelectModeActive {
                pv.isMultiSelectModeActive = false
                pv.onToolModeDeactivated?()
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isSnipModeActive {
                pv.isSnipModeActive = false
                pv.snipStartPoint = nil
                pv.currentSnipRect = nil
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isAddNoteModeActive {
                pv.isAddNoteModeActive = false
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isAddTextBoxModeActive {
                pv.isAddTextBoxModeActive = false
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isHighlighterActive {
                pv.isHighlighterActive = false
                self.repaintWithHotspots()
                return
            }
            if let pv = pdfView, pv.isLoupeActive {
                pv.isLoupeActive = false
                self.repaintWithHotspots()
                return
            }
        }
        super.keyDown(with: event)
    }

    @discardableResult
    public func copyCurrentSelectionOrFigures() -> Bool {
        if multiSelectedHotspots.count >= 2 {
            copyMultiSelectedFigures(layout: 0)
            return true
        }
        if let selected = activeSelectedImageDisplay() {
            let spot = selected.item.hotspotRepresentation(on: selected.page, pageIndex: selected.pageIndex)
            triggerHotspotCopy(spot, on: selected.page)
            return true
        }
        if let selectedText = activeSelectedTextLayerDisplay(), inlineTextView == nil {
            let text = selectedText.item.attributedText.string
            if !text.isEmpty {
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(text, forType: .string)
                pdfView?.onCustomToast?("✓ Text copied")
                return true
            }
        }
        return false
    }

    @discardableResult
    public func cutCurrentSelection() -> Bool {
        if let selected = activeSelectedImageDisplay() {
            let spot = selected.item.hotspotRepresentation(on: selected.page, pageIndex: selected.pageIndex)
            guard triggerHotspotCopy(spot, on: selected.page) else { return true }
            deleteSelectedAnnotation()
            pdfView?.onCustomToast?("✂️ Figure cut to clipboard — press ⌘V on any slide to paste")
            return true
        }
        if let selectedText = activeSelectedTextLayerDisplay(), inlineTextView == nil {
            let text = selectedText.item.attributedText.string
            if !text.isEmpty {
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            deleteSelectedAnnotation()
            pdfView?.onCustomToast?("✂️ Text cut")
            return true
        }
        if let ann = selectedTextAnnotation, inlineTextView == nil {
            let text = ann.contents ?? ""
            if !text.isEmpty {
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            deleteSelectedAnnotation()
            pdfView?.onCustomToast?("✂️ Text box cut")
            return true
        }
        return false
    }

    @discardableResult
    public func duplicateCurrentSelection() -> Bool {
        guard let pdfView = pdfView, let doc = pdfView.document else { return false }
        if let selected = activeSelectedImageDisplay() {
            let store = PDFImageLayerStore.configureDocument(doc)
            if let dup = store.duplicateItem(id: selected.item.id, onPage: selected.pageIndex, undoManager: self.window?.undoManager) {
                selectImageLayerItem(dup, on: selected.page)
                pdfView.invalidateRenderedPage(at: selected.pageIndex)
                invalidateLoupeCache()
                self.repaintWithHotspots()
                pdfView.onCustomToast?("✓ Figure duplicated")
                return true
            }
        }
        if let ann = selectedTextAnnotation, let page = selectedTextAnnotationPage, inlineTextView == nil {
            let pageIndex = doc.index(for: page)
            guard pageIndex != NSNotFound else { return false }
            let pageBounds = page.bounds(for: .mediaBox)
            let offsetX = min(max(pageBounds.minX + 4, ann.bounds.minX + 18), max(pageBounds.minX + 4, pageBounds.maxX - ann.bounds.width - 4))
            let offsetY = min(max(pageBounds.minY + 4, ann.bounds.minY - 18), max(pageBounds.minY + 4, pageBounds.maxY - ann.bounds.height - 4))
            let center = CGPoint(x: offsetX + ann.bounds.width * 0.5, y: offsetY + ann.bounds.height * 0.5)
            let native = ann as? NativeFreeTextAnnotation
            let font = ann.font ?? NSFont.systemFont(ofSize: 14)
            let traits = NSFontManager.shared.traits(of: font)
            let dupAnn = PDFAnnotationEngine.shared.addFreeTextBox(
                to: page,
                pageIndex: pageIndex,
                at: center,
                text: ann.contents ?? "",
                fontSize: font.pointSize,
                fontColor: ann.fontColor ?? .black,
                isBold: traits.contains(.boldFontMask),
                isItalic: traits.contains(.italicFontMask),
                alignment: ann.alignment,
                undoManager: self.window?.undoManager
            )
            if let dupNative = dupAnn as? NativeFreeTextAnnotation {
                dupNative.explicitWidth = native?.explicitWidth
                let fill = NativeFreeTextAnnotation.backgroundFill(of: ann)
                dupNative.hasBackgroundFill = fill.alphaComponent > 0.05
                dupNative.customBackgroundColor = fill
                dupNative.color = fill
            }
            dupAnn.bounds = CGRect(x: offsetX, y: offsetY, width: ann.bounds.width, height: ann.bounds.height)
            selectedTextAnnotation = dupAnn
            selectedTextAnnotationPage = page
            let rec = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: dupAnn, on: pageIndex),
                pageIndex: pageIndex,
                style: .freeText,
                color: .yellow,
                selectedText: "",
                noteText: dupAnn.contents ?? "",
                date: dupAnn.modificationDate ?? Date(),
                rect: dupAnn.bounds,
                annotation: dupAnn,
                page: page
            )
            pdfView.onTextAnnotationSelected?(rec)
            pdfView.forceRedrawAnnotations()
            self.repaintWithHotspots()
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
            pdfView.onCustomToast?("✓ Text box duplicated")
            return true
        }
        return false
    }

    @objc public func copy(_ sender: Any?) {
        if copyCurrentSelectionOrFigures() {
            return
        }
        pdfView?.copy(sender)
    }

    @objc public func cut(_ sender: Any?) {
        _ = cutCurrentSelection()
    }

    @objc public func paste(_ sender: Any?) {
        _ = pdfView?.pasteImageFromPasteboard()
    }

    public func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            if multiSelectedHotspots.count >= 2 || selectedImageItemID != nil || selectedTextLayerItemID != nil {
                return true
            }
            if let str = pdfView?.currentSelection?.string,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
        if item.action == #selector(cut(_:)) {
            return selectedImageItemID != nil || selectedTextAnnotation != nil || selectedTextLayerItemID != nil
        }
        if item.action == #selector(paste(_:)) {
            return NativePDFExtractor.shared.canPasteImage()
        }
        return validateCanvasMenuItem(item)
    }

    /// Never send a crop of the old page at a moved or replaced layer's new position.
    func figureVectorData(for hotspot: Hotspot, on page: PDFPage) -> Data? {
        guard hotspot.isVectorGraphic, let doc = page.document else { return nil }
        let index = doc.index(for: page)
        guard index != NSNotFound else { return nil }
        let item = PDFImageLayerStore.store(for: doc)?.existingItem(for: hotspot, on: index)
        guard item?.isModifiedFromBaseline != true else { return nil }
        let rect = hotspot.pdfRect(in: page.bounds(for: .mediaBox))
        return NativePDFExtractor.shared.extractVectorPDFSlice(from: page, pdfRect: rect, ignoreAnnotations: true)
    }

    @discardableResult
    internal func triggerHotspotCopy(_ hotspot: Hotspot, on page: PDFPage) -> Bool {
        guard let pdfView else { return false }
        let copied: Bool = autoreleasepool {
            if hotspot.kind == .image {
                guard let img = pdfView.image(for: hotspot, on: page) else { return false }
                let doc = pdfView.document
                let pageIndex = doc?.index(for: page) ?? NSNotFound
                let pageBounds = page.bounds(for: pdfView.displayBox)
                let pdfRect = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
                let normCenter = CGPoint(
                    x: (pdfRect.midX - pageBounds.minX) / max(1, pageBounds.width),
                    y: (pdfRect.midY - pageBounds.minY) / max(1, pageBounds.height)
                )
                let vectorPDF = figureVectorData(for: hotspot, on: page)
                guard NativePDFExtractor.shared.writeImageToPasteboard(
                    img, name: hotspot.imageName ?? "figure",
                    vectorPDFData: vectorPDF, isVectorSource: vectorPDF != nil,
                    pdfPointSize: pdfRect.size, normalizedCenter: normCenter,
                    sourcePageIndex: pageIndex != NSNotFound ? pageIndex : hotspot.pageIndex,
                    sourceDocumentURL: doc?.documentURL
                ) else { return false }
                if let doc, pageIndex != NSNotFound,
                   PDFImageLayerStore.store(for: doc)?.existingItem(for: hotspot, on: pageIndex)?.isModifiedFromBaseline == true {
                    pdfView.onCustomToast?("Copied edited figure pixels")
                } else if hotspot.isVectorGraphic && vectorPDF == nil {
                    pdfView.onCustomToast?("Copied high-resolution pixels. No isolated vector available.")
                } else {
                    pdfView.onHotspotClicked?(hotspot)
                }
                return true
            }
            let text = (hotspot.text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            let pb = NativePDFExtractor.activePasteboard
            pb.clearContents()
            guard pb.setString(HotspotCopyFormatter.text(
                text, documentURL: pdfView.document?.documentURL, pageIndex: hotspot.pageIndex,
                includeSource: UserDefaults.standard.bool(forKey: HotspotCopyFormatter.includeSourceDefaultsKey)
            ), forType: .string) else { return false }
            pdfView.onHotspotClicked?(hotspot)
            return true
        }
        guard copied else {
            pdfView.onCustomToast?("Copy failed. Try dragging a snip around the area.")
            return false
        }
        pdfView.copiedHotspotId = hotspot.id
        repaintWithHotspots()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            if self?.pdfView?.copiedHotspotId == hotspot.id {
                self?.pdfView?.copiedHotspotId = nil
                self?.repaintWithHotspots()
            }
        }
        return true
    }

    // MARK: - Drag and Drop (NSDraggingSource)
    func startDragging(hotspot: Hotspot, on page: PDFPage, event: NSEvent) {
        guard let pdfView = pdfView else { return }
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let pdfBox = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
        let viewRectInPdf = pdfView.convert(pdfBox, from: page)
        let localRect = self.convert(viewRectInPdf, from: pdfView)

        autoreleasepool {
            if hotspot.kind == .image {
                guard let image = pdfView.image(for: hotspot, on: page) else { return }

                let sanitizedRaw = (hotspot.imageName ?? "extracted_image")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let safeName = sanitizedRaw.isEmpty ? "extracted_image" : sanitizedRaw
                let uniqueName = "\(safeName)_\(UUID().uuidString.prefix(6)).png"

                let provider = ImageDragPromiseProvider(
                    delegate: self, image: image, preferredFileName: uniqueName,
                    vectorPDF: figureVectorData(for: hotspot, on: page)
                )
                activeDragPromiseProvider = provider

                let dragItem = NSDraggingItem(pasteboardWriter: provider)
                dragItem.setDraggingFrame(localRect, contents: image)
                self.beginDraggingSession(with: [dragItem], event: event, source: self)
            } else if hotspot.kind == .text {
                let text = hotspot.text ?? page.selection(for: pdfBox)?.string ?? ""
                let trimmed = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }

                let pbItem = NSPasteboardItem()
                pbItem.setString(trimmed, forType: .string)
                let dragItem = NSDraggingItem(pasteboardWriter: pbItem)
                dragItem.setDraggingFrame(localRect, contents: nil)
                self.beginDraggingSession(with: [dragItem], event: event, source: self)
            }
        }
    }

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    public func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        activeDragPromiseProvider = nil
    }

    // MARK: - NSFilePromiseProviderDelegate

    nonisolated public func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider as? ImageDragPromiseProvider)?.preferredFileName ?? "extracted_image.png"
    }

    nonisolated public func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        dragPromiseQueue
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let provider = filePromiseProvider as? ImageDragPromiseProvider,
              let contents = provider.vectorPDF ?? provider.encodedPNGData() else {
            completionHandler(CocoaError(.fileWriteUnknown))
            return
        }
        do {
            try contents.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

}
