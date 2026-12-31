import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

// MARK: - PDFOverlayView (Continuous Multi-Page Overlay)
public final class PDFOverlayView: NSView, NSDraggingSource, NSUserInterfaceValidations, NSFilePromiseProviderDelegate {
    public weak var pdfView: CustomPDFView?
    var trackingArea: NSTrackingArea?

    // Inline text editing state (Preview.app direct inline editing + real content-stream PDF text editing)
    internal var inlineTextView: InlinePDFTextView? = nil
    internal var inlineEditingAnnotation: PDFAnnotation? = nil
    internal var inlineEditingPage: PDFPage? = nil
    internal var inlineEditingTextLayerID: UUID? = nil
    /// True while this editing session holds an open undo group, so the whole session undoes as one.
    internal var hasOpenTextEditingUndoGroup: Bool = false
    /// Set by the first keystroke of a session.
    ///
    /// This is what tells a close apart from a commit. Clicking into text, arrowing through it and
    /// leaving again must change nothing at all, so a session that was never typed into closes
    /// through the restore path and registers no undo action — not even an empty group, which
    /// would otherwise cost the user a `⌘Z` that appears to do nothing.
    internal var didModifyTextDuringSession: Bool = false
    internal var inlineEditingTextLayerAnchorMinX: CGFloat = 0
    internal var inlineEditingTextLayerAnchorMaxY: CGFloat = 0
    internal var inlineEditingTextLayerAnchorBaselinePt: CGPoint? = nil
    internal var inlineEditingTextLayerAppliedScale: CGFloat = 1.0

    /// The paragraph currently open for editing, and its page. Kept so the caret can walk out of
    /// this block and into the next one in reading order without re-deriving the whole page.
    internal var activeTextBlock: PDFTextBlockModel.Block? = nil
    internal var activeTextBlockPage: PDFPage? = nil
    /// The page's paragraphs, cached for the duration of one editing session. Grouping is cheap
    /// but not free, and arrowing between blocks would otherwise redo it on every hop.
    internal var cachedPageBlocks: (pageRef: PDFPage, blocks: [PDFTextBlockModel.Block])? = nil
    /// Set while a cross-block hop is in flight, so closing the old editor does not also tear down
    /// the selection state the new one is about to receive.
    internal var isNavigatingBetweenBlocks: Bool = false
    /// Set while a Cover & Retype refusal sheet is open so background clicks/saves wait cleanly.
    public internal(set) var isPresentingTextRefusalSheet: Bool = false
    var inlineFreeTextOriginalContents: String = ""
    var inlineFreeTextOriginalBounds: CGRect = .zero
    var importedTextBoxDuringEdit: PDFAnnotation?
    
    // Preview.app selection handles state
    internal enum ResizeHandle {
        case topLeft, topCenter, topRight
        case middleLeft, middleRight
        case bottomLeft, bottomCenter, bottomRight

        var isLeft: Bool { self == .topLeft || self == .middleLeft || self == .bottomLeft }
        var isRight: Bool { self == .topRight || self == .middleRight || self == .bottomRight }
        var isTop: Bool { self == .topLeft || self == .topCenter || self == .topRight }
        var isBottom: Bool { self == .bottomLeft || self == .bottomCenter || self == .bottomRight }
        var isCorner: Bool { (isLeft || isRight) && (isTop || isBottom) }
    }

    internal var selectedTextAnnotation: PDFAnnotation? = nil
    internal var selectedTextAnnotationPage: PDFPage? = nil
    internal var selectedTextLayerItemID: UUID? = nil
    internal weak var selectedTextLayerPage: PDFPage? = nil
    internal var selectedImageItemID: UUID? = nil
    internal weak var selectedImagePage: PDFPage? = nil

    // Transparent drag state for moving committed content-stream TextLayerItems
    internal var dragCandidateTextLayerID: UUID? = nil
    internal weak var dragCandidateTextLayerPage: PDFPage? = nil
    internal var dragTextLayerStartLocation: NSPoint = .zero
    internal var dragTextLayerInitialBounds: CGRect = .zero
    internal var dragTextLayerWasAlreadySelected: Bool = false
    internal var isDraggingTextLayerItem: Bool = false
    internal var liveTextLayerDragDelta: CGPoint = .zero
    internal var liveTextLayerPreviewItem: TextLayerItem? = nil

    internal var activeResizeHandle: ResizeHandle? = nil
    internal weak var resizeTargetAnnotation: PDFAnnotation? = nil
    internal weak var resizeTargetPage: PDFPage? = nil
    internal var resizeTargetImageItemID: UUID? = nil
    internal weak var resizeTargetImagePage: PDFPage? = nil
    internal var resizeInitialBounds: CGRect = .zero
    internal var resizeInitialExplicitWidth: CGFloat? = nil
    internal var resizeInitialFont: NSFont? = nil
    internal var resizeStartLocation: NSPoint = .zero

    // Interactive Image-Layer drag/resize sprite state (120fps without mutating PDFPage.annotations)
    internal struct PendingCommitSprite {
        let itemID: UUID
        let item: ImageLayerItem
        weak var page: PDFPage?
        let rect: CGRect
        var targetToken: Int
    }

    internal var dragCandidateImageItemID: UUID? = nil
    internal weak var dragCandidateImagePage: PDFPage? = nil
    internal weak var dragTargetImagePage: PDFPage? = nil
    internal var dragImageStartLocation: NSPoint = .zero
    internal var dragImageInitialBounds: CGRect = .zero
    internal var dragCandidateWasAlreadySelected: Bool = false
    internal var didMoveOrResizePastThreshold: Bool = false
    internal var isDraggingImageItem: Bool = false
    internal var liveImageDragRect: CGRect? = nil
    internal var liveImagePreviewItem: ImageLayerItem? = nil
    internal var pendingCommitSprite: PendingCommitSprite? = nil
    internal var hasPendingCommitSprite: Bool { pendingCommitSprite != nil }
    var preClickLivePageSnapshot: PDFImageLayerLivePageRegistry.LivePageSnapshot? = nil
    var preClickCommittedRevision: Int = 0
    var lastStagedCursorClosedHand: Bool = false
    var activeSpriteContentScale: CGFloat = 0
    var lastPrewarmedHoveredHotspotID: UUID? = nil

    // Hardware-composited CALayers for 120fps drag/resize and atomic mouseUp tile handoff
    lazy var dragViewportContainer: CALayer = {
        let l = CALayer()
        l.zPosition = 10
        l.masksToBounds = true
        l.isHidden = true
        return l
    }()
    lazy var dragSpriteLayer: CALayer = {
        let l = CALayer()
        l.zPosition = 1
        l.contentsGravity = .resize
        l.magnificationFilter = .trilinear
        l.minificationFilter = .trilinear
        l.isHidden = true
        return l
    }()
    lazy var dragChromeLayer: CALayer = {
        let l = CALayer()
        l.zPosition = 2
        l.isHidden = true
        return l
    }()
    var dragGuidesLayer: CAShapeLayer?
    var dragSelectionFrameLayer: CAShapeLayer?
    var dragHandleLayers: [CAShapeLayer] = []
    var dragLayersInstalled = false
    var activeChromeItemID: UUID? = nil
    var lastSoftwareDragDirtyRect: NSRect? = nil

    // Live snap guides when moving/resizing annotations
    internal var activeSnapVerticalOverlayX: CGFloat? = nil
    internal var activeSnapHorizontalOverlayY: CGFloat? = nil

    // Loupe inspection state & 120 FPS page tile cache
    internal var isOptionKeyPressed: Bool = false
    internal var isLoupeEnabled: Bool = false
    internal var currentMousePoint: NSPoint? = nil
    internal var lastLoupeDirtyRect: NSRect?
    var loupeCachedImage: CGImage?
    var loupeCachedPageIndex: Int = -1
    var loupeCachedAnnotationCount: Int = -1
    var loupeCachedImageRevision: Int = -1
    var loupeCachedScale: CGFloat = 0
    var loupeCachedDisplayRect: CGRect = .zero
    var loupeLayersInstalled = false
    var loupeShadowLayer: CALayer?
    var loupeClipLayer: CALayer?
    var loupeContentLayer: CALayer?
    var loupeInnerRimLayer: CAShapeLayer?
    var loupeReticleLayer: CAShapeLayer?
    var loupeBadgeLayer: CATextLayer?
    var loupeDisplayedCGImageID: ObjectIdentifier?

    internal var isGPULoupeVisible: Bool {
        !(loupeShadowLayer?.isHidden ?? true)
    }

    internal func invalidateLoupeCache() {
        loupeCachedImage = nil
        loupeCachedPageIndex = -1
        loupeCachedAnnotationCount = -1
        loupeCachedImageRevision = -1
        loupeCachedScale = 0
        loupeDisplayedCGImageID = nil
        loupeContentLayer?.contents = nil
        if !(isOptionKeyPressed || isLoupeEnabled), let shadow = loupeShadowLayer, !shadow.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shadow.isHidden = true
            CATransaction.commit()
        }
    }

    func ensureLoupeLayersInstalled() {
        guard !loupeLayersInstalled else { return }
        self.wantsLayer = true
        guard let hostLayer = self.layer else { return }
        loupeLayersInstalled = true

        let loupeRadius: CGFloat = 85.0
        let loupeDiameter: CGFloat = loupeRadius * 2.0
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        let shadow = CALayer()
        shadow.zPosition = 20
        shadow.masksToBounds = false
        shadow.isHidden = true
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOpacity = 0.40
        shadow.shadowOffset = CGSize(width: 0, height: -4)
        shadow.shadowRadius = 12.0
        shadow.shadowPath = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: loupeDiameter, height: loupeDiameter), transform: nil)

        let clip = CALayer()
        clip.frame = CGRect(x: 0, y: 0, width: loupeDiameter, height: loupeDiameter)
        clip.cornerRadius = loupeRadius
        clip.masksToBounds = true
        clip.backgroundColor = NSColor.white.cgColor
        clip.borderWidth = 3.5
        clip.borderColor = NSColor(white: 0.12, alpha: 0.95).cgColor
        clip.contentsScale = backingScale

        let content = CALayer()
        content.contentsGravity = .resize
        content.magnificationFilter = .trilinear
        content.minificationFilter = .trilinear
        content.contentsScale = backingScale
        clip.addSublayer(content)
        shadow.addSublayer(clip)

        let innerRim = CAShapeLayer()
        innerRim.frame = CGRect(x: 0, y: 0, width: loupeDiameter, height: loupeDiameter)
        innerRim.path = CGPath(ellipseIn: CGRect(x: 2.5, y: 2.5, width: loupeDiameter - 5.0, height: loupeDiameter - 5.0), transform: nil)
        innerRim.fillColor = nil
        innerRim.strokeColor = NSColor.white.withAlphaComponent(0.4).cgColor
        innerRim.lineWidth = 1.0
        innerRim.contentsScale = backingScale
        shadow.addSublayer(innerRim)

        let reticle = CAShapeLayer()
        reticle.frame = CGRect(x: 0, y: 0, width: loupeDiameter, height: loupeDiameter)
        let rPath = CGMutablePath()
        rPath.move(to: CGPoint(x: loupeRadius - 12, y: loupeRadius))
        rPath.addLine(to: CGPoint(x: loupeRadius + 12, y: loupeRadius))
        rPath.move(to: CGPoint(x: loupeRadius, y: loupeRadius - 12))
        rPath.addLine(to: CGPoint(x: loupeRadius, y: loupeRadius + 12))
        reticle.path = rPath
        reticle.fillColor = nil
        reticle.strokeColor = NSColor.systemTeal.withAlphaComponent(0.7).cgColor
        reticle.lineWidth = 1.2
        reticle.contentsScale = backingScale
        shadow.addSublayer(reticle)

        let badge = CATextLayer()
        badge.frame = CGRect(x: loupeRadius - 48, y: -22, width: 96, height: 18)
        badge.contentsScale = backingScale
        badge.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        badge.fontSize = 11
        badge.foregroundColor = NSColor.white.cgColor
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        badge.cornerRadius = 5.0
        badge.alignmentMode = .center
        badge.string = "🔬 2.5× Loupe"
        shadow.addSublayer(badge)

        hostLayer.addSublayer(shadow)
        loupeShadowLayer = shadow
        loupeClipLayer = clip
        loupeContentLayer = content
        loupeInnerRimLayer = innerRim
        loupeReticleLayer = reticle
        loupeBadgeLayer = badge
    }

    internal func updateGPULoupe(at mousePoint: NSPoint?) {
        guard HardwareProfile.current.gpuLoupeEnabled else { return }
        guard (isOptionKeyPressed || isLoupeEnabled),
              let mousePoint,
              bounds.contains(mousePoint),
              let pdfView = pdfView,
              let page = pdfView.page(for: pdfView.convert(mousePoint, from: self), nearest: true) else {
            if let shadow = loupeShadowLayer, !shadow.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                shadow.isHidden = true
                CATransaction.commit()
            }
            return
        }

        ensureLoupeLayersInstalled()
        guard let shadow = loupeShadowLayer,
              let contentLayer = loupeContentLayer else { return }

        let loupeRadius: CGFloat = 85.0
        let loupeDiameter: CGFloat = loupeRadius * 2.0
        let loupeRect = CGRect(
            x: mousePoint.x - loupeRadius,
            y: mousePoint.y - loupeRadius,
            width: loupeDiameter,
            height: loupeDiameter
        )

        let mouseInPdf = pdfView.convert(mousePoint, from: self)
        let pagePoint = pdfView.convert(mouseInPdf, to: page)
        let transform = page.transform(for: pdfView.displayBox)
        let visualPoint = pagePoint.applying(transform)
        let zoomFactor = max(2.0, pdfView.scaleFactor * 1.5)
        let displayRect = page.bounds(for: pdfView.displayBox).applying(transform).standardized

        let pageIdx = pdfView.document?.index(for: page) ?? -1
        let annCount = page.annotations.count
        let imgRev = NativePDFPage.liveRevision(for: page)
        let backingScale = window?.backingScaleFactor ?? 2.0
        let desiredScale = min(HardwareProfile.current.loupeMaxScale, max(3.0, zoomFactor * backingScale))

        if loupeCachedImage == nil ||
           loupeCachedPageIndex != pageIdx ||
           loupeCachedAnnotationCount != annCount ||
           loupeCachedImageRevision != imgRev ||
           abs(loupeCachedScale - desiredScale) > 0.75 {
            loupeCachedImage = NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: desiredScale)
            loupeCachedPageIndex = pageIdx
            loupeCachedAnnotationCount = annCount
            loupeCachedImageRevision = imgRev
            loupeCachedScale = desiredScale
            loupeCachedDisplayRect = displayRect
            loupeDisplayedCGImageID = nil
        }

        guard let cachedCG = loupeCachedImage else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shadow.isHidden = true
            CATransaction.commit()
            return
        }

        let imageID = ObjectIdentifier(cachedCG)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadow.isHidden = false
        shadow.frame = loupeRect
        if loupeDisplayedCGImageID != imageID {
            contentLayer.contents = cachedCG
            loupeDisplayedCGImageID = imageID
        }
        contentLayer.contentsScale = backingScale
        contentLayer.frame = CGRect(
            x: loupeRadius + (loupeCachedDisplayRect.minX - visualPoint.x) * zoomFactor,
            y: loupeRadius + (loupeCachedDisplayRect.minY - visualPoint.y) * zoomFactor,
            width: loupeCachedDisplayRect.width * zoomFactor,
            height: loupeCachedDisplayRect.height * zoomFactor
        )
        loupeBadgeLayer?.string = String(format: "🔬 %.1f× Loupe", zoomFactor)
        CATransaction.commit()
    }

    func loupeDirtyRect(at point: NSPoint) -> NSRect {
        let r: CGFloat = 85.0
        let baseRect = NSRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
        // Account for 3.5pt bezel, 12pt shadow blur, and the 2.5x badge below
        return baseRect.insetBy(dx: -20, dy: -26)
    }

    // Drag-and-drop & Click detection
    /// Kept alive for the duration of a figure drag session.
    var activeDragPromiseProvider: ImageDragPromiseProvider?
    nonisolated let dragPromiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "app.extractinteract.ExtractInteract.DragPromise"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 2
        return q
    }()
    internal var dragCandidateHotspot: Hotspot? = nil
    internal var dragCandidatePage: PDFPage? = nil
    internal var dragStartPoint: NSPoint? = nil

    // Interactive annotation repositioning/dragging state
    internal var dragCandidateAnnotation: PDFAnnotation? = nil
    internal var dragCandidateAnnotationPage: PDFPage? = nil
    internal var dragCandidateAnnotationWasAlreadySelected: Bool = false
    internal var dragAnnotationStartLocation: NSPoint = .zero
    internal var dragAnnotationInitialBounds: CGRect = .zero
    internal var isDraggingAnnotation: Bool = false

    // Multi-selection for side-by-side / vertical / grid stitching (Shift+Click / Shift+Drag / Multi-Select Mode)
    internal var multiSelectedHotspots: [(hotspot: Hotspot, page: PDFPage)] = []
    internal var marqueeStartPoint: NSPoint? = nil
    internal var currentMarqueeRect: NSRect? = nil

    internal func notifyMultiSelectionChanged() {
        pdfView?.onMultiSelectHotspotsChanged?(multiSelectedHotspots.map(\.hotspot))
    }

    public func syncMultiSelection(with hotspots: [Hotspot]) {
        guard let doc = pdfView?.document else {
            multiSelectedHotspots.removeAll()
            self.repaintWithHotspots()
            return
        }
        multiSelectedHotspots = hotspots.compactMap { h in
            guard let pg = doc.page(at: h.pageIndex) else { return nil }
            return (h, pg)
        }
        self.repaintWithHotspots()
    }

    public func clearMultiSelection() {
        guard !multiSelectedHotspots.isEmpty else { return }
        multiSelectedHotspots.removeAll()
        notifyMultiSelectionChanged()
        self.repaintWithHotspots()
    }

    public func cancelPendingImageDragOrResize() {
        if let doc = pdfView?.document, let store = PDFImageLayerStore.store(for: doc) {
            if let dID = dragCandidateImageItemID, let dPage = dragCandidateImagePage {
                let pIdx = doc.index(for: dPage)
                if pIdx != NSNotFound {
                    _ = store.restoreAfterNoOpClick(
                        itemID: dID,
                        onPage: pIdx,
                        preClickSnapshot: preClickLivePageSnapshot,
                        expectedCommittedRevision: preClickCommittedRevision
                    )
                }
            }
            if let rID = resizeTargetImageItemID, let rPage = resizeTargetImagePage {
                let pIdx = doc.index(for: rPage)
                if pIdx != NSNotFound {
                    _ = store.restoreAfterNoOpClick(
                        itemID: rID,
                        onPage: pIdx,
                        preClickSnapshot: preClickLivePageSnapshot,
                        expectedCommittedRevision: preClickCommittedRevision
                    )
                }
            }
        }
        dragCandidateImageItemID = nil
        dragCandidateImagePage = nil
        dragCandidateWasAlreadySelected = false
        didMoveOrResizePastThreshold = false
        isDraggingImageItem = false
        activeResizeHandle = nil
        resizeTargetImageItemID = nil
        resizeTargetImagePage = nil
        pendingCommitSprite = nil
        preClickLivePageSnapshot = nil
        preClickCommittedRevision = 0
        lastStagedCursorClosedHand = false
        liveImageDragRect = nil
        liveImagePreviewItem = nil
        activeSnapVerticalOverlayX = nil
        activeSnapHorizontalOverlayY = nil
        lastSoftwareDragDirtyRect = nil
        syncHardwareDragLayers()
    }

    func ensureDragLayersInstalled() {
        guard !dragLayersInstalled else { return }
        self.wantsLayer = true
        guard let hostLayer = self.layer else { return }
        dragLayersInstalled = true

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        dragSpriteLayer.contentsScale = scale

        let guides = CAShapeLayer()
        guides.strokeColor = NSColor.systemCyan.withAlphaComponent(0.85).cgColor
        guides.fillColor = nil
        guides.lineWidth = 1.0
        guides.lineDashPattern = [4.0, 3.0]
        guides.contentsScale = scale
        dragChromeLayer.addSublayer(guides)
        dragGuidesLayer = guides

        let frameLayer = CAShapeLayer()
        frameLayer.strokeColor = NSColor.systemTeal.withAlphaComponent(0.95).cgColor
        frameLayer.fillColor = nil
        frameLayer.lineWidth = 1.6
        frameLayer.contentsScale = scale
        dragChromeLayer.addSublayer(frameLayer)
        dragSelectionFrameLayer = frameLayer

        let handlePath = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 9.0, height: 9.0), transform: nil)
        dragHandleLayers = (0..<8).map { _ in
            let handleLayer = CAShapeLayer()
            handleLayer.frame = CGRect(x: 0, y: 0, width: 9.0, height: 9.0)
            handleLayer.path = handlePath
            handleLayer.fillColor = NSColor.white.cgColor
            handleLayer.strokeColor = NSColor.systemTeal.withAlphaComponent(0.95).cgColor
            handleLayer.lineWidth = 1.5
            handleLayer.shadowColor = NSColor.black.cgColor
            handleLayer.shadowOpacity = 0.28
            handleLayer.shadowOffset = CGSize(width: 0, height: -1)
            handleLayer.shadowRadius = 2.0
            handleLayer.contentsScale = scale
            dragChromeLayer.addSublayer(handleLayer)
            return handleLayer
        }

        dragViewportContainer.addSublayer(dragSpriteLayer)
        dragViewportContainer.addSublayer(dragChromeLayer)
        hostLayer.addSublayer(dragViewportContainer)
    }

    /// Updates hardware-composited `CALayer`s for 120fps drag/resize and seamless `mouseUp` handoff.
    internal func syncHardwareDragLayers() {
        let isPressStaged = (dragCandidateImageItemID != nil && dragCandidateImageItemID == liveImagePreviewItem?.id && liveImageDragRect != nil)
        let isInteractiveDragOrResize = isDraggingImageItem || isPressStaged || (activeResizeHandle != nil && resizeTargetImageItemID != nil)
        let activeItem = pendingCommitSprite?.item ?? (isInteractiveDragOrResize ? liveImagePreviewItem : nil)
        let activeRect = pendingCommitSprite?.rect ?? (isInteractiveDragOrResize ? liveImageDragRect : nil)
        let activePage = pendingCommitSprite?.page ?? dragTargetImagePage ?? dragCandidateImagePage ?? resizeTargetImagePage ?? selectedImagePage

        let shouldShowHardware = (activeItem != nil)
            && (activeRect != nil)
            && (activePage != nil)
            && !(isLoupeEnabled || isOptionKeyPressed)

        guard shouldShowHardware,
              let pdfView = pdfView,
              let previewItem = activeItem,
              let dragRect = activeRect,
              let pPage = activePage else {
            activeChromeItemID = nil
            if dragLayersInstalled && (!dragViewportContainer.isHidden || !dragSpriteLayer.isHidden || !dragChromeLayer.isHidden) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dragViewportContainer.isHidden = true
                dragSpriteLayer.isHidden = true
                dragSpriteLayer.contents = nil
                dragChromeLayer.isHidden = true
                CATransaction.commit()
            }
            return
        }

        ensureDragLayersInstalled()
        guard dragLayersInstalled else { return }

        let viewport = visibleDocumentViewport()
        let viewRect = pdfView.convert(dragRect, from: pPage)
        let overlayRect = self.convert(viewRect, from: pdfView)
        let localOverlayRect = overlayRect.offsetBy(dx: -viewport.origin.x, dy: -viewport.origin.y)
        let localFrameRect = localOverlayRect.insetBy(dx: -1.5, dy: -1.5)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let scaleChanged = abs(activeSpriteContentScale - scale) > 0.01
        let showChromeForActiveItem = (selectedImageItemID == previewItem.id)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        dragViewportContainer.frame = viewport
        if dragViewportContainer.isHidden {
            dragViewportContainer.isHidden = false
        }

        let targetContents: AnyObject? = previewItem.cgImage
        if (dragSpriteLayer.contents as AnyObject?) !== targetContents {
            dragSpriteLayer.contents = previewItem.cgImage
        }
        if scaleChanged {
            dragSpriteLayer.contentsScale = scale
        }
        dragSpriteLayer.frame = localOverlayRect
        let shouldHideSprite = (previewItem.cgImage == nil)
        if dragSpriteLayer.isHidden != shouldHideSprite {
            dragSpriteLayer.isHidden = shouldHideSprite
        }

        if showChromeForActiveItem {
            activeChromeItemID = previewItem.id
            dragChromeLayer.frame = dragViewportContainer.bounds
            if dragChromeLayer.isHidden {
                dragChromeLayer.isHidden = false
            }
            if scaleChanged {
                dragSelectionFrameLayer?.contentsScale = scale
            }
            dragSelectionFrameLayer?.path = CGPath(rect: localFrameRect, transform: nil)

            let centers = clampedHandleCenters(for: localFrameRect, within: dragViewportContainer.bounds)
            for (idx, handleLayer) in dragHandleLayers.enumerated() where idx < centers.count {
                let pt = centers[idx].point
                if scaleChanged {
                    handleLayer.contentsScale = scale
                }
                handleLayer.frame = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9.0, height: 9.0)
            }

            if activeSnapVerticalOverlayX != nil || activeSnapHorizontalOverlayY != nil {
                let guidePath = CGMutablePath()
                if let gx = activeSnapVerticalOverlayX {
                    let lx = gx - viewport.origin.x
                    guidePath.move(to: CGPoint(x: lx, y: 0))
                    guidePath.addLine(to: CGPoint(x: lx, y: viewport.height))
                }
                if let gy = activeSnapHorizontalOverlayY {
                    let ly = gy - viewport.origin.y
                    guidePath.move(to: CGPoint(x: 0, y: ly))
                    guidePath.addLine(to: CGPoint(x: viewport.width, y: ly))
                }
                if scaleChanged {
                    dragGuidesLayer?.contentsScale = scale
                }
                dragGuidesLayer?.path = guidePath
            } else if dragGuidesLayer?.path != nil {
                dragGuidesLayer?.path = nil
            }
        } else {
            activeChromeItemID = nil
            if !dragChromeLayer.isHidden {
                dragChromeLayer.isHidden = true
            }
            if dragGuidesLayer?.path != nil {
                dragGuidesLayer?.path = nil
            }
        }

        if scaleChanged {
            activeSpriteContentScale = scale
        }

        CATransaction.commit()
    }

    func clearPendingCommitSpriteAndRefreshRestingSelection() {
        pendingCommitSprite = nil
        if !isDraggingImageItem && activeResizeHandle == nil {
            liveImageDragRect = nil
            liveImagePreviewItem = nil
        }
        syncHardwareDragLayers()
        self.repaintWithHotspots()
    }

    internal func activeSelectedImageDisplay() -> (item: ImageLayerItem, page: PDFPage, pageIndex: Int, rect: CGRect)? {
        guard let doc = pdfView?.document,
              let itemID = selectedImageItemID,
              let page = selectedImagePage else { return nil }
        let pageIdx = doc.index(for: page)
        guard pageIdx != NSNotFound,
              let item = PDFImageLayerStore.store(for: doc)?.item(id: itemID, onPage: pageIdx) else { return nil }
        let displayRect = (liveImagePreviewItem?.id == itemID ? liveImageDragRect : nil) ?? item.rect
        return (item, page, pageIdx, displayRect)
    }

    public func clearImageSelection() {
        selectedImageItemID = nil
        selectedImagePage = nil
        if let doc = pdfView?.document {
            PDFImageLayerStore.store(for: doc)?.clearSelection()
        }
        syncHardwareDragLayers()
    }

    public func clearTextLayerSelection() {
        selectedTextLayerItemID = nil
        selectedTextLayerPage = nil
    }

    internal func activeSelectedTextLayerDisplay() -> (item: TextLayerItem, page: PDFPage, pageIndex: Int, rect: CGRect)? {
        guard let doc = pdfView?.document,
              let itemID = selectedTextLayerItemID,
              let page = selectedTextLayerPage else { return nil }
        let pageIdx = doc.index(for: page)
        guard pageIdx != NSNotFound,
              let item = PDFImageLayerStore.store(for: doc)?.textItem(id: itemID, onPage: pageIdx) else { return nil }
        let rect = isDraggingTextLayerItem && dragCandidateTextLayerID == itemID
            ? item.rect.offsetBy(dx: liveTextLayerDragDelta.x, dy: liveTextLayerDragDelta.y)
            : item.rect
        return (item, page, pageIdx, rect)
    }

    public func selectImageLayerItem(_ item: ImageLayerItem, on page: PDFPage) {
        selectedTextAnnotation = nil
        selectedTextAnnotationPage = nil
        clearTextLayerSelection()
        selectedImageItemID = item.id
        selectedImagePage = page
        if let doc = pdfView?.document {
            let pIdx = doc.index(for: page)
            if pIdx != NSNotFound {
                PDFImageLayerStore.configureDocument(doc).selectItem(item.id, onPage: pIdx)
            }
        }
        pdfView?.onTextAnnotationDeselected?()
        syncHardwareDragLayers()
        self.repaintWithHotspots()
    }

    // MARK: - Invalidation

    var wasShowingViewportBoundContent = false

    /// Repaints this view and the hotspot boxes, which live in per-page overlays that PDFKit scrolls and
    /// zooms with their pages. Use this for every state change (hover, copy flash, selection, tool modes,
    /// new hotspots). Plain `needsDisplay = true` repaints this view only; overriding that property to
    /// forward the repaint does not work, because AppKit does not go through the Swift override.
    func repaintWithHotspots() {
        needsDisplay = true
        pdfView?.invalidateHotspotOverlays()
    }

    /// True when this view is drawing something whose position depends on where the document is scrolled:
    /// note badges, text boxes, a selection frame, the snip rectangle or the loupe.
    var hasViewportBoundContent: Bool {
        guard let pdfView = pdfView else { return false }
        if inlineTextView != nil || selectedTextAnnotation != nil || selectedTextLayerItemID != nil || isDraggingTextLayerItem || selectedImageItemID != nil || liveImageDragRect != nil || pendingCommitSprite != nil { return true }
        if isLoupeEnabled || isOptionKeyPressed { return true }
        if pdfView.isSnipModeActive && pdfView.currentSnipRect != nil { return true }
        for page in pdfView.visiblePages {
            for annotation in page.annotations {
                let type = annotation.type
                if type == "Text" || type == "FreeText" { return true }
            }
        }
        return false
    }

    /// Called on every scroll step and page change. The hotspot boxes move with their pages on their own,
    /// so this view is repainted only while it shows something that has to follow the scroll position,
    /// plus once more after that content has left the screen.
    func viewportDidChange() {
        syncHardwareDragLayers()
        let showsContent = hasViewportBoundContent
        if showsContent || wasShowingViewportBoundContent {
            needsDisplay = true
        }
        wasShowingViewportBoundContent = showsContent
    }

    // Keyboard accessibility focus
    internal var focusedHotspotIndex: Int? = nil

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        self.layer?.masksToBounds = true
        if #available(macOS 14.0, *) {
            self.clipsToBounds = true
        }
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType"), .png, .tiff])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        self.layer?.masksToBounds = true
        if #available(macOS 14.0, *) {
            self.clipsToBounds = true
        }
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType"), .png, .tiff])
    }

    // MARK: - Drag and Drop Destination (Accepts PDFs and Images from Finder / Figure Shelf)
    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pboard = sender.draggingPasteboard
        if let types = pboard.types,
           types.contains(.fileURL)
            || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
            || types.contains(.png)
            || types.contains(.tiff) {
            return .copy
        }
        return []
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
        return []
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        return pdfView?.handleDraggedPasteboard(sender.draggingPasteboard, atWindowPoint: sender.draggingLocation) ?? false
    }

    public internal(set) var currentViewport: NSRect = .zero

    internal func visibleDocumentViewport() -> NSRect {
        guard let pdfView = pdfView else { return bounds }
        if let scrollView = findScrollView(in: pdfView) {
            let clipView = scrollView.contentView
            let clipInPdf = pdfView.convert(clipView.bounds, from: clipView)
            let vp = self.convert(clipInPdf, from: pdfView)
            return vp.intersection(bounds)
        }
        return bounds
    }

    func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

}
