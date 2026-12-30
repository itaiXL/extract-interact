import Foundation
import CoreGraphics

/// Exact outline in the image frame's own unit coordinates. The page transform,
/// a move and a resize can all change the frame without changing this outline.
/// Paths are immutable. Only their drawing commands are stored in the figure cache.
nonisolated struct ImageHitPath: Codable, Hashable, @unchecked Sendable {
    private let path: CGPath
    private let evenOdd: Bool

    init?(path: CGPath, in frame: CGRect, evenOdd: Bool) {
        guard frame.width > 0, frame.height > 0 else { return nil }
        var transform = CGAffineTransform(translationX: -frame.minX, y: -frame.minY)
            .concatenating(CGAffineTransform(scaleX: 1 / frame.width, y: 1 / frame.height))
        guard let local = path.copy(using: &transform) else { return nil }
        self.path = local
        self.evenOdd = evenOdd
    }

    func contains(_ point: CGPoint) -> Bool {
        path.contains(point, using: evenOdd ? .evenOdd : .winding)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.evenOdd == rhs.evenOdd && CFEqual(lhs.path, rhs.path)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(evenOdd)
        hasher.combine(CFHash(path))
    }

    private enum Segment: Codable {
        case move(CGPoint)
        case line(CGPoint)
        case quad(CGPoint, CGPoint)
        case cubic(CGPoint, CGPoint, CGPoint)
        case close
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(evenOdd)
        var segments: [Segment] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let p = element.points
            switch element.type {
            case .moveToPoint: segments.append(.move(p[0]))
            case .addLineToPoint: segments.append(.line(p[0]))
            case .addQuadCurveToPoint: segments.append(.quad(p[0], p[1]))
            case .addCurveToPoint: segments.append(.cubic(p[0], p[1], p[2]))
            case .closeSubpath: segments.append(.close)
            @unknown default: break
            }
        }
        try container.encode(segments)
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        evenOdd = try container.decode(Bool.self)
        let segments = try container.decode([Segment].self)
        let outline = CGMutablePath()
        for segment in segments {
            switch segment {
            case .move(let p): outline.move(to: p)
            case .line(let p): outline.addLine(to: p)
            case .quad(let c, let p): outline.addQuadCurve(to: p, control: c)
            case .cubic(let c1, let c2, let p): outline.addCurve(to: p, control1: c1, control2: c2)
            case .close: outline.closeSubpath()
            }
        }
        path = outline.copy() ?? outline
    }
}

/// Category of clickable hotspot on a slide or document page.
nonisolated public enum HotspotKind: String, Codable, Sendable {
    case image
    case text
}

/// A clickable, high-resolution hotspot on a document page (figure, photo, diagram, scan, or text block).
/// Uses normalized coordinates (0.0 to 1.0) with origin at the top-left of the page.
nonisolated public struct Hotspot: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let pageIndex: Int // 0-based page index
    public let x: CGFloat     // 0.0 to 1.0 (left / totalWidth)
    public let y: CGFloat     // 0.0 to 1.0 (top / totalHeight)
    public let width: CGFloat // 0.0 to 1.0 (width / totalWidth)
    public let height: CGFloat// 0.0 to 1.0 (height / totalHeight)
    public let kind: HotspotKind
    public let text: String?
    public let imageName: String?
    public let sliceNames: [String]?
    public let sliceRects: [CGRect]?
    public let pairedShadowNames: [String]?
    public let pairedShadowRects: [CGRect]?
    public let drawIndex: Int?
    public let formPath: [String]?
    public let isVectorGraphic: Bool
    /// True for a text hotspot drawn in rendering mode 3 or 7, which paint no ink at all.
    ///
    /// A scanned page carries an OCR layer like this over its figures. Those boxes are often tiny
    /// and so win the smallest-element tie-break in hit-testing, stealing clicks from the figure
    /// underneath — which is the whole content of the page. Nothing visible is there to click.
    ///
    /// Decoded with `decodeIfPresent` and defaulted to `false`, so hotspot caches written before
    /// this field existed keep loading: an older cache simply reports every hotspot as visible,
    /// which is what it already assumed.
    public let isInvisibleOCR: Bool

    /// Rectangular placements need no auxiliary geometry. For a skewed / rotated
    /// image or nonrectangular clip the frame is only a quick rejection test.
    var imageHitPaths: [ImageHitPath]?

    func contains(_ point: CGPoint, inFrame frame: CGRect) -> Bool {
        guard frame.contains(point) else { return false }
        guard let imageHitPaths else { return true }
        let local = CGPoint(x: (point.x - frame.minX) / frame.width,
                            y: (point.y - frame.minY) / frame.height)
        return imageHitPaths.allSatisfy { $0.contains(local) }
    }

    public init(
        id: UUID = UUID(),
        pageIndex: Int,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        kind: HotspotKind = .image,
        text: String? = nil,
        imageName: String? = nil,
        sliceNames: [String]? = nil,
        sliceRects: [CGRect]? = nil,
        pairedShadowNames: [String]? = nil,
        pairedShadowRects: [CGRect]? = nil,
        drawIndex: Int? = nil,
        formPath: [String]? = nil,
        isVectorGraphic: Bool = false,
        isInvisibleOCR: Bool = false
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.kind = kind
        self.text = text
        self.imageName = imageName
        self.sliceNames = sliceNames
        self.sliceRects = sliceRects
        self.pairedShadowNames = pairedShadowNames
        self.pairedShadowRects = pairedShadowRects
        self.drawIndex = drawIndex
        self.formPath = formPath
        self.isVectorGraphic = isVectorGraphic
        self.isInvisibleOCR = isInvisibleOCR
    }

    private enum CodingKeys: String, CodingKey {
        case id, pageIndex, x, y, width, height, kind, text, imageName, sliceNames, sliceRects
        case pairedShadowNames, pairedShadowRects, drawIndex, formPath, isVectorGraphic
        case isInvisibleOCR, imageHitPaths
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        pageIndex = try c.decode(Int.self, forKey: .pageIndex)
        x = try c.decode(CGFloat.self, forKey: .x)
        y = try c.decode(CGFloat.self, forKey: .y)
        width = try c.decode(CGFloat.self, forKey: .width)
        height = try c.decode(CGFloat.self, forKey: .height)
        kind = try c.decode(HotspotKind.self, forKey: .kind)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        imageName = try c.decodeIfPresent(String.self, forKey: .imageName)
        sliceNames = try c.decodeIfPresent([String].self, forKey: .sliceNames)
        sliceRects = try c.decodeIfPresent([CGRect].self, forKey: .sliceRects)
        pairedShadowNames = try c.decodeIfPresent([String].self, forKey: .pairedShadowNames)
        pairedShadowRects = try c.decodeIfPresent([CGRect].self, forKey: .pairedShadowRects)
        drawIndex = try c.decodeIfPresent(Int.self, forKey: .drawIndex)
        formPath = try c.decodeIfPresent([String].self, forKey: .formPath)
        isVectorGraphic = try c.decodeIfPresent(Bool.self, forKey: .isVectorGraphic) ?? false
        // Absent in every cache written before this field existed, and `false` is exactly what
        // those caches meant: nothing was known to be invisible.
        isInvisibleOCR = try c.decodeIfPresent(Bool.self, forKey: .isInvisibleOCR) ?? false
        imageHitPaths = try c.decodeIfPresent([ImageHitPath].self, forKey: .imageHitPaths)
    }

    /// Normalized rectangle in top-left origin space
    public var normalizedRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// Converts normalized coordinates into native PDF page coordinates (bottom-left origin),
    /// taking into account the page media/crop box offset.
    /// In PDFKit, PDFView and PDFPage operate in intrinsic page space and handle view rotation automatically.
    public func pdfRect(in pageBounds: CGRect, rotation: Int = 0) -> CGRect {
        let pdfX = pageBounds.origin.x + x * pageBounds.width
        let pdfY = pageBounds.origin.y + (1.0 - y - height) * pageBounds.height
        let pdfW = width * pageBounds.width
        let pdfH = height * pageBounds.height

        let rawRect = CGRect(x: pdfX, y: pdfY, width: max(1, pdfW), height: max(1, pdfH))
        let inter = rawRect.intersection(pageBounds)
        return inter.isNull ? rawRect : inter
    }

    /// Projects a top-left normalized bounding box from rotated visual display space (e.g. Vision OCR on a
    /// rendered rotated page) back into canonical unrotated `mediaBox` top-left normalized coordinates.
    public static func normalizedMediaBoxRect(
        fromDisplayNormalizedRect displayNorm: CGRect,
        mediaBox: CGRect,
        transformToDisplay: CGAffineTransform
    ) -> CGRect {
        guard mediaBox.width > 0, mediaBox.height > 0 else { return displayNorm }
        let displayRect = mediaBox.applying(transformToDisplay).standardized
        guard displayRect.width > 0, displayRect.height > 0 else { return displayNorm }

        let visRect = CGRect(
            x: displayRect.minX + displayNorm.origin.x * displayRect.width,
            y: displayRect.minY + (1.0 - displayNorm.origin.y - displayNorm.height) * displayRect.height,
            width: displayNorm.width * displayRect.width,
            height: displayNorm.height * displayRect.height
        )
        let pdfRect = visRect.applying(transformToDisplay.inverted()).standardized
        let nx = max(0, min(1, (pdfRect.minX - mediaBox.minX) / mediaBox.width))
        let ny = max(0, min(1, (mediaBox.maxY - pdfRect.maxY) / mediaBox.height))
        let nw = max(0, min(1 - nx, pdfRect.width / mediaBox.width))
        let nh = max(0, min(1 - ny, pdfRect.height / mediaBox.height))
        return CGRect(x: nx, y: ny, width: nw, height: nh)
    }

    /// Determines if a normalized bounding box qualifies as a valid visual element rather than a background or noise.
    public static func isValidCandidate(_ rect: CGRect, allowFullBleed: Bool = false) -> Bool {
        // Discard full slide backgrounds only when not explicitly allowed as a legitimate full-bleed slide figure
        let isFullBackground = !allowFullBleed && (rect.width >= 0.94 && rect.height >= 0.94)

        // Discard extreme aspect ratio banner strips (e.g. PowerPoint header/footer bars >= 4.0:1) at top or bottom margin
        let isWideBanner = (rect.width >= 0.82) && (rect.width / max(0.001, rect.height) >= 4.0) && (rect.origin.y <= 0.05 || (rect.origin.y + rect.height) >= 0.95)

        // Discard vertical background column stripes spanning full slide height
        let isFullHeightColumn = (rect.height >= 0.88) && (rect.origin.y <= 0.05) && ((rect.origin.y + rect.height) >= 0.95) && (rect.width < 0.88)

        // Discard thin separator lines and decorative divider rules (both horizontal and vertical)
        let aspectH = rect.width / max(0.0001, rect.height)
        let aspectV = rect.height / max(0.0001, rect.width)
        let isThinRule = (aspectH > 15.0 && rect.height < 0.025) || (aspectV > 15.0 && rect.width < 0.025)
        let isThinSeparator = (rect.width >= 0.82 && rect.height <= 0.06) || (rect.height >= 0.85 && rect.width <= 0.04)

        // Discard tiny artifacts, bullet symbols, or footer icons (keeps legitimate table icons and small diagrams)
        let isTooSmall = rect.width < 0.030 || rect.height < 0.030 || (rect.width * rect.height < 0.0018)

        // Discard offscreen artifacts
        let isOffscreen = rect.origin.x < -0.05 || rect.origin.y < -0.05 ||
                          rect.origin.x > 1.05 || rect.origin.y > 1.05

        return !isFullBackground && !isWideBanner && !isFullHeightColumn && !isThinSeparator && !isThinRule && !isTooSmall && !isOffscreen
    }

    /// Iterative geometric merger that unifies sliced image strips (e.g. from PowerPoint PDF exports)
    /// into cohesive photos/scans, while strictly discarding background fills and off-screen artifacts.
    /// Overlapping photos and distinct normal-sized photos are strictly preserved as individual intact boxes.
    public static func mergeBoxes(_ rawBoxes: [CGRect], allowFullBleed: Bool = false) -> [CGRect] {
        // Defer thin-rule/small-size filters until AFTER merging so photos sliced into thin strips (<2.5%) heal first.
        var candidates = rawBoxes.filter { rect in
            rect.width > 0 && rect.height > 0 &&
            rect.origin.x >= -0.05 && rect.origin.y >= -0.05 &&
            rect.origin.x <= 1.05 && rect.origin.y <= 1.05
        }
        guard !candidates.isEmpty else { return [] }
        if candidates.count == 1 {
            return candidates.filter { isValidCandidate($0, allowFullBleed: allowFullBleed) }
        }

        // Filter out full-width tiled presentation background canvases if present
        if !allowFullBleed {
            let fullWidth = candidates.filter { $0.width >= 0.82 }
            if fullWidth.count >= 2 {
                let totalH = fullWidth.reduce(0.0) { $0 + $1.height }
                let minX = fullWidth.map { $0.origin.x }.min() ?? 0
                let maxX = fullWidth.map { $0.origin.x }.max() ?? 0
                if abs(maxX - minX) <= 0.035 && totalH >= 0.50 {
                    candidates.removeAll { fullWidth.contains($0) }
                }
            }
        }

        var boxes = candidates
        var changed = true
        var iterations = 0
        let maxIterations = 20

        while changed && iterations < maxIterations {
            changed = false
            iterations += 1
            var newBoxes: [CGRect] = []
            var used = Array(repeating: false, count: boxes.count)

            for i in 0..<boxes.count {
                if used[i] { continue }
                var b1 = boxes[i]
                var x1 = b1.origin.x
                var y1 = b1.origin.y
                var r1 = x1 + b1.size.width
                var bBot1 = y1 + b1.size.height

                for j in (i + 1)..<boxes.count {
                    if used[j] { continue }
                    let b2 = boxes[j]
                    let x2 = b2.origin.x
                    let y2 = b2.origin.y
                    let r2 = x2 + b2.size.width
                    let bBot2 = y2 + b2.size.height

                    // Overlapping photos in a collage must NEVER be merged into a single distorted box,
                    // but allow minor seam overlap (up to 2.5%) for PowerPoint sliced image strips
                    let overlapW = min(r1, r2) - max(x1, x2)
                    let overlapH = min(bBot1, bBot2) - max(y1, y2)
                    if overlapW > 0.025 && overlapH > 0.025 {
                        continue
                    }

                    // Slices of a single picture touch seamlessly with near-zero gap (gap <= 0.0025 or small seam overlap).
                    // Positive gaps (> 0.003) represent empty space or borders between distinct pictures.
                    let vertAlign = abs(x1 - x2) <= 0.015 && abs(r1 - r2) <= 0.015
                    let vertSeamGap = min(abs(y2 - bBot1), abs(y1 - bBot2))
                    let vertTouch = (vertSeamGap <= 0.0025) || (overlapH > 0 && overlapH <= 0.012 && overlapW >= min(r1 - x1, r2 - x2) * 0.90)

                    let horizAlign = abs(y1 - y2) <= 0.015 && abs(bBot1 - bBot2) <= 0.015
                    let horizSeamGap = min(abs(x2 - r1), abs(x1 - r2))
                    let horizTouch = (horizSeamGap <= 0.0025) || (overlapW > 0 && overlapW <= 0.010 && overlapH >= min(bBot1 - y1, bBot2 - y2) * 0.90)

                    if (vertAlign && vertTouch) || (horizAlign && horizTouch) {
                        let newX = min(x1, x2)
                        let newY = min(y1, y2)
                        let newR = max(r1, r2)
                        let newBot = max(bBot1, bBot2)

                        b1 = CGRect(x: newX, y: newY, width: newR - newX, height: newBot - newY)
                        x1 = b1.origin.x
                        y1 = b1.origin.y
                        r1 = x1 + b1.size.width
                        bBot1 = y1 + b1.size.height

                        used[j] = true
                        changed = true
                    }
                }

                newBoxes.append(b1)
                used[i] = true
            }
            boxes = newBoxes
        }

        return boxes.filter { isValidCandidate($0, allowFullBleed: allowFullBleed) }
    }
}
