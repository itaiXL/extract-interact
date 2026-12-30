import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

/// Draws the figure masks, detached/inserted editable figures, and hotspot boxes of one page.
///
/// PDFKit keeps one of these on top of each visible page inside `NSScrollView` and moves and scales
/// it with the page in CoreAnimation, so scrolling and zooming stay 100% locked to page coordinates
/// with zero viewport drift or redraw overhead. It never takes mouse events; clicks are handled by
/// `PDFOverlayView`.
public final class HotspotPageOverlayView: NSView {
    private weak var pdfView: CustomPDFView?
    private weak var page: PDFPage?
    private var lastDrawnCoverageRect: CGRect = .zero
    private var shapeLayerPool: [CAShapeLayer] = []
    private lazy var shapeContainerLayer: CALayer = {
        let l = CALayer()
        l.zPosition = 1
        l.masksToBounds = false
        return l
    }()
    private var shapeContainerInstalled = false

    init(pdfView: CustomPDFView, page: PDFPage) {
        self.pdfView = pdfView
        self.page = page
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) {
        fatalError("HotspotPageOverlayView is created in code only")
    }

    public override var isOpaque: Bool { false }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func setFrameSize(_ newSize: NSSize) {
        let prev = frame.size
        super.setFrameSize(newSize)
        if abs(newSize.width - prev.width) > 0.5 || abs(newSize.height - prev.height) > 0.5 {
            lastDrawnCoverageRect = .zero
            layer?.masksToBounds = false
            setNeedsDisplay(bounds)
        }
    }

    /// Reconciles frame against the parent `PDFPageView` and invalidates the full overlay bounds so
    /// magnification transitions never leave a horizontally clipped sparse AppKit `ContentLayer`.
    func invalidateFullOverlay() {
        if let sv = superview,
           !sv.bounds.isEmpty,
           (abs(frame.origin.x - sv.bounds.origin.x) > 0.25
            || abs(frame.origin.y - sv.bounds.origin.y) > 0.25
            || abs(frame.size.width - sv.bounds.size.width) > 0.5
            || abs(frame.size.height - sv.bounds.size.height) > 0.5) {
            frame = sv.bounds
        }
        layer?.masksToBounds = false
        lastDrawnCoverageRect = .zero
        setNeedsDisplay(bounds)
        layer?.setNeedsDisplay()
    }

    /// Returns `true` when scrolling/panning exposed an area inside `bounds` not covered by the
    /// last paint pass (e.g., panning up after a pinch-zoom centered lower on the page).
    func needsRedrawForExposedViewport() -> Bool {
        guard !bounds.isEmpty, !lastDrawnCoverageRect.isEmpty else { return false }
        let exposed = visibleRect.intersection(bounds)
        guard !exposed.isNull, exposed.width > 1, exposed.height > 1 else { return false }
        return !lastDrawnCoverageRect.insetBy(dx: -1.0, dy: -1.0).contains(exposed)
    }

    // MARK: Accessibility

    public override func isAccessibilityElement() -> Bool { false }

    /// One element per visible box, so VoiceOver can find the figures and text blocks on the page.
    public override func accessibilityChildren() -> [Any]? {
        guard let pdfView = pdfView, let page = page, let doc = pdfView.document else { return [] }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return [] }
        let prepared = pdfView.preparedHotspots(forPage: pageIndex)
        let imageSpots = pdfView.isImageHotspotsVisible ? pdfView.activeImageHotspots(on: page, pageIndex: pageIndex) : []
        let spots = imageSpots + (pdfView.isTextHotspotsVisible ? prepared.texts : [])
        let pageBounds = page.bounds(for: pdfView.displayBox)
        var figureNumber = 0
        return spots.map { spot -> NSAccessibilityElement in
            let element = NSAccessibilityElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(
                spot.pdfRect(in: pageBounds).offsetBy(dx: -pageBounds.minX, dy: -pageBounds.minY)
            )
            if spot.kind == .image {
                figureNumber += 1
                element.setAccessibilityRole(.image)
                element.setAccessibilityLabel("Figure \(figureNumber) on page \(pageIndex + 1)")
            } else {
                element.setAccessibilityRole(.staticText)
                element.setAccessibilityLabel("Text block")
                element.setAccessibilityValue(spot.text ?? "")
            }
            return element
        }
    }

    /// How many times AppKit has asked this view to draw. Lets tests confirm that a state change repaints it.
    private(set) var drawCount = 0

    private func ensureShapeContainerInstalled() {
        guard !shapeContainerInstalled else { return }
        self.wantsLayer = true
        guard let hostLayer = self.layer else { return }
        shapeContainerInstalled = true
        shapeContainerLayer.frame = bounds
        hostLayer.addSublayer(shapeContainerLayer)
    }

    private func hidePooledShapeLayers(startingAt startIdx: Int) {
        for idx in startIdx..<shapeLayerPool.count {
            let layer = shapeLayerPool[idx]
            if !layer.isHidden {
                layer.isHidden = true
            }
        }
    }

    private func acquirePooledShapeLayer(at poolIndex: inout Int, scale: CGFloat) -> CAShapeLayer {
        ensureShapeContainerInstalled()
        let layer: CAShapeLayer
        if poolIndex < shapeLayerPool.count {
            layer = shapeLayerPool[poolIndex]
        } else {
            layer = CAShapeLayer()
            shapeLayerPool.append(layer)
            shapeContainerLayer.addSublayer(layer)
        }
        poolIndex += 1
        layer.isHidden = false
        layer.contentsScale = scale
        layer.frame = bounds
        return layer
    }

    public override func draw(_ dirtyRect: NSRect) {
        drawCount += 1
        let covered = dirtyRect.intersection(bounds)
        if !covered.isNull && !covered.isEmpty {
            lastDrawnCoverageRect = lastDrawnCoverageRect.isEmpty
                ? covered
                : lastDrawnCoverageRect.union(covered)
        }

        var nextPoolIdx = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            hidePooledShapeLayers(startingAt: nextPoolIdx)
            CATransaction.commit()
        }

        if shapeContainerInstalled {
            shapeContainerLayer.frame = bounds
        }

        guard let pdfView = pdfView, let page = page, let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return }

        let fixedOverlay = pdfView.overlayView
        let multiSelected = fixedOverlay?.multiSelectedHotspots ?? []
        let isLoupeShowing = (fixedOverlay?.isLoupeEnabled ?? false) || (fixedOverlay?.isOptionKeyPressed ?? false)

        guard pdfView.isImageHotspotsVisible || pdfView.isTextHotspotsVisible ||
              !pdfView.searchMatchedHotspotIds.isEmpty || !multiSelected.isEmpty else { return }

        let activeDragHideID: UUID? = fixedOverlay?.pendingCommitSprite?.itemID
            ?? ((fixedOverlay?.liveImageDragRect != nil) ? fixedOverlay?.liveImagePreviewItem?.id : nil)

        let prepared = pdfView.preparedHotspots(forPage: pageIndex)
        let textSpots: [Hotspot]
        if pdfView.isTextHotspotsVisible {
            textSpots = prepared.texts
        } else if !pdfView.searchMatchedHotspotIds.isEmpty {
            textSpots = prepared.texts.filter { pdfView.searchMatchedHotspotIds.contains($0.id) }
        } else {
            textSpots = []
        }
        let imageSpots = (pdfView.isImageHotspotsVisible || !multiSelected.isEmpty) ? pdfView.activeImageHotspots(on: page, pageIndex: pageIndex) : []
        guard !imageSpots.isEmpty || !textSpots.isEmpty else { return }

        // This view's coordinates are the page's display box in points, so sizes that should look the
        // same at every zoom level (line widths, badge text) are divided by the zoom factor.
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let unit = 1.0 / max(0.05, pdfView.scaleFactor)
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

        func addBoxShape(
            rect: NSRect,
            radius: CGFloat,
            lineWidth: CGFloat,
            strokeColor: NSColor,
            fillColor: NSColor?,
            dashPattern: [NSNumber]? = nil
        ) {
            let layer = acquirePooledShapeLayer(at: &nextPoolIdx, scale: backingScale)
            let cr = min(radius * unit, min(rect.width, rect.height) * 0.5)
            layer.path = CGPath(roundedRect: rect, cornerWidth: cr, cornerHeight: cr, transform: nil)
            layer.fillColor = fillColor?.cgColor
            layer.strokeColor = strokeColor.cgColor
            layer.lineWidth = lineWidth * unit
            layer.lineCap = .butt
            layer.lineDashPattern = dashPattern
        }

        for h in imageSpots + textSpots {
            if let activeDragHideID, h.id == activeDragHideID { continue }

            // In Edit Mode, text is edited in place by clicking directly unless the user explicitly toggled [T].
            if h.kind == .text,
               pdfView.isImageEditModeActive,
               !pdfView.isTextHotspotsVisible,
               pdfView.activeSearchHotspotId != h.id,
               !pdfView.searchMatchedHotspotIds.contains(h.id),
               !multiSelected.contains(where: { $0.hotspot.id == h.id }),
               pdfView.copiedHotspotId != h.id {
                continue
            }

            // PDFKit rotates the page overlay host together with the page. Shape
            // layers and accessibility frames therefore use unrotated box coordinates.
            let rect = h.pdfRect(in: pageBounds).offsetBy(dx: -pageBounds.minX, dy: -pageBounds.minY)
            let shouldDrawBadge = rect.insetBy(dx: -260 * unit, dy: -80 * unit).intersects(dirtyRect)

            if let multiIdx = multiSelected.firstIndex(where: { $0.hotspot.id == h.id }) {
                // Multi-selected for horizontal stitch comparison (Vivid Purple)
                addBoxShape(
                    rect: rect,
                    radius: 4,
                    lineWidth: 3.0,
                    strokeColor: .systemPurple,
                    fillColor: NSColor.systemPurple.withAlphaComponent(0.28)
                )
                if shouldDrawBadge {
                    drawBadge(text: "📸 #\(multiIdx + 1) (Stitch)", for: rect, unit: unit, tintColor: .systemPurple)
                }
            } else if pdfView.activeSearchHotspotId == h.id {
                // Active Search Focus Match (Bright Glowing Gold)
                addBoxShape(
                    rect: rect,
                    radius: 4,
                    lineWidth: 3.0,
                    strokeColor: .systemOrange,
                    fillColor: NSColor.systemYellow.withAlphaComponent(0.35)
                )
                if shouldDrawBadge {
                    drawBadge(text: "🔍 Search Match", for: rect, unit: unit, tintColor: .systemOrange)
                }
            } else if pdfView.searchMatchedHotspotIds.contains(h.id) {
                addBoxShape(
                    rect: rect,
                    radius: 3,
                    lineWidth: 2.0,
                    strokeColor: .systemYellow,
                    fillColor: NSColor.systemYellow.withAlphaComponent(0.20)
                )
            } else if pdfView.copiedHotspotId == h.id {
                addBoxShape(
                    rect: rect,
                    radius: 4,
                    lineWidth: 2.5,
                    strokeColor: .systemGreen,
                    fillColor: NSColor.systemGreen.withAlphaComponent(0.28)
                )
                if shouldDrawBadge {
                    drawBadge(text: "✓ Copied to Clipboard!", for: rect, unit: unit, tintColor: .systemGreen)
                }
            } else if !isLoupeShowing,
                      pdfView.hoveredHotspot?.id == h.id,
                      !(h.kind == .image && pdfView.overlayView?.selectedImageItemID == h.id) {
                // Hovered state (suppressed while loupe is actively magnifying)
                let tintColor = h.kind == .image ? NSColor.systemTeal : NSColor.systemOrange
                addBoxShape(
                    rect: rect,
                    radius: 4,
                    lineWidth: 2.5,
                    strokeColor: tintColor,
                    fillColor: tintColor.withAlphaComponent(pdfView.isImageEditModeActive ? 0.20 : 0.24)
                )

                if shouldDrawBadge {
                    let label: String
                    if h.kind == .image {
                        label = pdfView.isImageEditModeActive
                            ? "✋ Drag to Move / Resize  •  ⌘C Copy  •  ⌫ Delete"
                            : "📷 Click to Copy  •  Double-Click to Edit"
                    } else if pdfView.isImageEditModeActive {
                        label = "✏️ Click to Edit Text on Slide"
                    } else {
                        let preview = (h.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let truncated = preview.count > 34 ? String(preview.prefix(32)) + "…" : preview
                        label = truncated.isEmpty ? "📝 Click to Copy Text" : "📝 Copy: \"\(truncated)\""
                    }
                    drawBadge(text: label, for: rect, unit: unit, tintColor: tintColor)
                }
            } else {
                // Resting border: unmistakable solid outline + corner ticks in Edit Mode vs subtle dashed in Read Mode
                let tintColor = h.kind == .image
                    ? NSColor.systemTeal.withAlphaComponent(pdfView.isImageEditModeActive ? 0.90 : 0.72)
                    : NSColor.systemOrange.withAlphaComponent(pdfView.isImageEditModeActive ? 0.85 : 0.72)
                if pdfView.isImageEditModeActive {
                    addBoxShape(
                        rect: rect,
                        radius: 3,
                        lineWidth: 1.8,
                        strokeColor: tintColor,
                        fillColor: nil
                    )
                    let tickLen = min(10.0 * unit, min(rect.width, rect.height) * 0.25)
                    if tickLen >= 3.0 * unit {
                        let ticksPath = CGMutablePath()
                        // Bottom-left
                        ticksPath.move(to: CGPoint(x: rect.minX, y: rect.minY + tickLen))
                        ticksPath.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
                        ticksPath.addLine(to: CGPoint(x: rect.minX + tickLen, y: rect.minY))
                        // Bottom-right
                        ticksPath.move(to: CGPoint(x: rect.maxX - tickLen, y: rect.minY))
                        ticksPath.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                        ticksPath.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + tickLen))
                        // Top-left
                        ticksPath.move(to: CGPoint(x: rect.minX, y: rect.maxY - tickLen))
                        ticksPath.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                        ticksPath.addLine(to: CGPoint(x: rect.minX + tickLen, y: rect.maxY))
                        // Top-right
                        ticksPath.move(to: CGPoint(x: rect.maxX - tickLen, y: rect.maxY))
                        ticksPath.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                        ticksPath.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - tickLen))

                        let tickLayer = acquirePooledShapeLayer(at: &nextPoolIdx, scale: backingScale)
                        tickLayer.path = ticksPath
                        tickLayer.fillColor = nil
                        tickLayer.strokeColor = tintColor.cgColor
                        tickLayer.lineWidth = 2.6 * unit
                        tickLayer.lineCap = .round
                        tickLayer.lineDashPattern = nil
                    }
                } else {
                    addBoxShape(
                        rect: rect,
                        radius: 3,
                        lineWidth: 1.6,
                        strokeColor: tintColor,
                        fillColor: nil,
                        dashPattern: [NSNumber(value: Double(5.0 * unit)), NSNumber(value: Double(3.0 * unit))]
                    )
                }
            }
        }
    }

    /// A small label above the box, or just inside its top edge when there is no room on the page above it.
    private func drawBadge(text: String, for localRect: NSRect, unit: CGFloat, tintColor: NSColor, textColor: NSColor = .white) {
        // Unlike the border, instructions should stay horizontal as PDFKit turns
        // the page. Lay them out in display space and undo only that rotation.
        let context = NSGraphicsContext.current?.cgContext
        let rotation = page?.rotation ?? 0
        let toDisplay = CGAffineTransform(rotationAngle: -CGFloat(rotation) * .pi / 180)
        let rect = localRect.applying(toDisplay).standardized
        let area = bounds.applying(toDisplay).standardized
        context?.saveGState()
        defer { context?.restoreGState() }
        context?.concatenate(toDisplay.inverted())
        let font = NSFont.systemFont(ofSize: 11 * unit, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX = 8 * unit
        let padY = 3 * unit
        let gap = 4 * unit
        let edge = 6 * unit
        let badgeW = textSize.width + padX * 2
        let badgeH = textSize.height + padY * 2

        let badgeX = max(area.minX + edge, min(rect.minX, area.maxX - badgeW - edge))
        let badgeY: CGFloat
        if rect.maxY + badgeH + gap <= area.maxY {
            badgeY = rect.maxY + gap
        } else {
            badgeY = max(area.minY + edge, rect.maxY - badgeH - gap)
        }
        let badgeRect = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)

        tintColor.withAlphaComponent(0.95).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 5 * unit, yRadius: 5 * unit).fill()
        (text as NSString).draw(at: NSPoint(x: badgeX + padX, y: badgeY + padY), withAttributes: attrs)
    }
}

// MARK: - Copy formatting

/// Decides what goes on the clipboard when a text block is copied.
nonisolated enum HotspotCopyFormatter {
    /// User default (Bool): add a source line under copied text. Off unless the user turns it on.
    static let includeSourceDefaultsKey = "viewerCopyTextWithSource"

    /// The copied text, followed by "— <document>, p. <page>" when a source line is wanted.
    static func text(_ text: String, documentURL: URL?, pageIndex: Int, includeSource: Bool) -> String {
        guard includeSource else { return text }
        let page = "p. \(pageIndex + 1)"
        guard let name = documentURL?.deletingPathExtension().lastPathComponent, !name.isEmpty else {
            return "\(text)\n— \(page)"
        }
        return "\(text)\n— \(name), \(page)"
    }
}

