// Port of the Mac NativePDFExtractor scanner. Keep PDF scanning off the main actor.
import Foundation
import CoreGraphics
import PDFKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Native CoreGraphics PDF Content Stream Parser (100% Quartz / Sandboxed)

/// High-performance, sandboxed, 100% native CoreGraphics content stream operator parser.
/// Parses PDF operator streams ('q', 'Q', 'cm', 'Do') directly from `CGPDFPage.pageRef`
/// to extract exact mathematical vector bounding boxes of embedded images (/Image)
/// and nested form xobjects (/Form) with zero external dependencies.
///
/// Not tied to the main actor: one scanner instance must be used from one thread at a time, on a page
/// whose document is not being drawn or read elsewhere.
nonisolated public final class PDFImageScanner: @unchecked Sendable {
    /// A clip path in page space with the winding rule it was established under. The `CGPath` is an
    /// immutable copy, which is why the unchecked conformance is sound.
    public struct ClipPath: @unchecked Sendable {
        public let path: CGPath
        public let isEvenOdd: Bool
    }

    /// How an image XObject's own pixel grid is oriented in page space.
    public enum PixelPlacement: Sendable, Equatable {
        /// The grid is axis-aligned: `quarterTurns` counter-clockwise, then `mirrored` horizontally.
        /// Every such placement is a pure pixel permutation, so it can be applied without resampling.
        case axisAligned(quarterTurns: Int, mirrored: Bool)
        /// Rotated by something other than a quarter turn, or skewed: needs one resample.
        case arbitrary

        /// Classifies a placement matrix that maps the image's unit square into a y-up space.
        public static func of(_ ctm: CGAffineTransform) -> PixelPlacement {
            let tolerance: CGFloat = 1e-3
            let a = ctm.a, b = ctm.b, c = ctm.c, d = ctm.d
            if abs(b) < tolerance && abs(c) < tolerance, abs(a) > tolerance, abs(d) > tolerance {
                if d > 0 {
                    return .axisAligned(quarterTurns: 0, mirrored: a < 0)
                }
                return .axisAligned(quarterTurns: 2, mirrored: a > 0)
            }
            if abs(a) < tolerance && abs(d) < tolerance, abs(b) > tolerance, abs(c) > tolerance {
                if b > 0 {
                    return .axisAligned(quarterTurns: 1, mirrored: c > 0)
                }
                return .axisAligned(quarterTurns: 3, mirrored: c < 0)
            }
            return .arbitrary
        }
    }

    public struct ExtractedImage: Sendable {
        public let name: String
        public let rect: CGRect // Visible clipped bounds in native bottom-left PDF page coordinates
        public let unclippedRect: CGRect
        public let hasSMask: Bool
        public let hasMatte: Bool
        /// True when the image carries an explicit `/Mask`: either a stencil mask stream or a
        /// colour-key array. Both punch holes in the image, so it is not opaque.
        public let hasMask: Bool
        public let rawWidth: Int
        public let rawHeight: Int
        public let clipVertexCount: Int
        public let drawIndex: Int
        public let formPath: [String]
        /// Exact page-space transformation matrix (`CTM`) applied to the `[0,1]×[0,1]` image XObject when drawn.
        public let ctm: CGAffineTransform
        /// True when the image's CTM has positive horizontal/vertical scaling and no rotation/skew/mirroring.
        public let isAxisAlignedUpright: Bool
        /// Clip paths in force when the image was drawn, in page space. Empty means unclipped —
        /// but only trust that when `clipIsExact` is true.
        public let clipPaths: [ClipPath]
        /// False when some clip could not be captured exactly, so `clipPaths` is incomplete and the
        /// visible shape is only known by `rect`. Callers that need the true shape must not proceed.
        public let clipIsExact: Bool
        /// Non-stroking alpha (`/ca`) in force when the image was drawn.
        public let fillAlpha: CGFloat
        /// True when a non-`Normal` `/BM` blend mode or an ExtGState `/SMask` was in force, so what
        /// the image paints depends on whatever is already underneath it.
        public let hasCompositedState: Bool

        /// True only when this image paints over whatever is behind it without letting any of it through:
        /// no image `/SMask`, `/Mask` or `/Matte`, full `/ca`, normal blend mode and no ExtGState soft
        /// mask. Only then can content drawn *behind* it be disregarded.
        public var isFullyOpaque: Bool {
            !hasSMask && !hasMask && !hasMatte && !hasCompositedState && fillAlpha >= 0.999
        }

        /// Classifies the image's pixel grid against the page axes. A quarter-turn or mirrored
        /// placement is a pure permutation of the source pixels, so it costs no quality to apply.
        public var pixelPlacement: PixelPlacement {
            let tolerance: CGFloat = 1e-3
            let a = ctm.a, b = ctm.b, c = ctm.c, d = ctm.d
            if abs(b) < tolerance && abs(c) < tolerance, abs(a) > tolerance, abs(d) > tolerance {
                // +u runs along page x, +v along page y.
                // d > 0 keeps the image upright; d < 0 flips it, which reads as a 180 turn plus a mirror.
                if d > 0 {
                    return .axisAligned(quarterTurns: 0, mirrored: a < 0)
                }
                return .axisAligned(quarterTurns: 2, mirrored: a > 0)
            }
            if abs(a) < tolerance && abs(d) < tolerance, abs(b) > tolerance, abs(c) > tolerance {
                // +u runs along page y, +v along page x: a quarter turn, possibly mirrored.
                if b > 0 {
                    return .axisAligned(quarterTurns: 1, mirrored: c > 0)
                }
                return .axisAligned(quarterTurns: 3, mirrored: c < 0)
            }
            return .arbitrary
        }

        public var isVisiblyCropped: Bool {
            let unclippedArea = max(1e-6, unclippedRect.width * unclippedRect.height)
            let visibleArea = rect.width * rect.height
            return visibleArea < 0.96 * unclippedArea
        }

        public var nativePixelsPerPoint: CGFloat {
            guard rawWidth > 0 && rawHeight > 0 else { return 0 }
            let pxX = CGFloat(rawWidth) / max(1.0, unclippedRect.width)
            let pxY = CGFloat(rawHeight) / max(1.0, unclippedRect.height)
            return max(pxX, pxY)
        }
    }

    public struct ExtractedVectorPrimitive: Sendable {
        public let rect: CGRect // In native bottom-left PDF page coordinates
        public let curveCount: Int
        public let drawIndex: Int
        public let isOpaqueRectFill: Bool
    }

    /// Handles the two four-operand Bezier operators, which differ only in which control point is
    /// implied: `v` reuses the current point as the first control, `y` reuses the end point as the
    /// second. Treating them alike would bend the curve the wrong way.
    private func appendTwoPointCurve(from scanner: CGPDFScannerRef, secondControlIsFirstOperand: Bool) {
        var xa: CGPDFReal = 0, ya: CGPDFReal = 0, xb: CGPDFReal = 0, yb: CGPDFReal = 0
        if CGPDFScannerPopNumber(scanner, &yb) && CGPDFScannerPopNumber(scanner, &xb) &&
           CGPDFScannerPopNumber(scanner, &ya) && CGPDFScannerPopNumber(scanner, &xa) {
            let operand = CGPoint(x: xa, y: ya).applying(currentCTM)
            let end = CGPoint(x: xb, y: yb).applying(currentCTM)
            expandPendingPathBounds(withPagePoint: operand)
            expandPendingPathBounds(withPagePoint: end)
            appendPendingPath { path in
                if path.isEmpty { path.move(to: operand) }
                let current = path.currentPoint
                if secondControlIsFirstOperand {
                    path.addCurve(to: end, control1: current, control2: operand)
                } else {
                    path.addCurve(to: end, control1: operand, control2: end)
                }
            }
        }
        pendingPathRect = nil
        pendingPathVertexCount += 1
        pendingPathCurveCount += 1
    }

    /// Adds the current path to the clip, keeping both its exact geometry and its bounding box.
    /// The exact path lets a non-rectangular clip be honoured instead of approximated.
    private func applyPendingClip(isEvenOdd: Bool) {
        currentClipVertexCount = max(currentClipVertexCount, pendingPathVertexCount)

        if pendingPathIsComplete, let pending = pendingPath, !pending.isEmpty, let immutable = pending.copy() {
            currentClipPaths.append(ClipPath(path: immutable, isEvenOdd: isEvenOdd))
        } else {
            // The path was not fully captured, so no caller may treat the clip as exactly known.
            currentClipIsExact = false
        }

        // An even-odd clip can contain several rectangles, including holes. The
        // last 're' alone is not its extent. An empty intersection stays empty.
        if let bounds = pendingPathBounds {
            currentClipRect = currentClipRect.intersection(bounds.standardized)
        }
    }

    /// Accumulates the current path in **page space** so a clip can later be applied exactly rather
    /// than approximated by its bounding box.
    private func appendPendingPath(_ build: (CGMutablePath) -> Void) {
        guard pendingPathPointCount < 4000 else {
            // Refuse to grow without bound; the path is then only known by its box.
            pendingPathIsComplete = false
            return
        }
        let path = pendingPath ?? CGMutablePath()
        build(path)
        pendingPath = path
        pendingPathPointCount += 1
    }

    private func expandPendingPathBounds(withPagePoint p: CGPoint) {
        if let existing = pendingPathBounds {
            let minX = min(existing.minX, p.x)
            let maxX = max(existing.maxX, p.x)
            let minY = min(existing.minY, p.y)
            let maxY = max(existing.maxY, p.y)
            pendingPathBounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            pendingPathBounds = CGRect(origin: p, size: .zero)
        }
    }

    private func recordPathPaint(isFill: Bool) {
        if pendingPathBounds != nil, rawVectorPrimitives.count >= 2500 {
            // The record is now incomplete, so no caller may conclude that a region is free of ink.
            didReachVectorPrimitiveLimit = true
        }
        if var bounds = pendingPathBounds, rawVectorPrimitives.count < 2500 {
            bounds = bounds.standardized
            bounds = bounds.intersection(currentClipRect)
            if !bounds.isNull && (bounds.width > 0.5 || bounds.height > 0.5) {
                let isOpaqueRectFill = isFill
                    && pendingPathRect != nil
                    && pendingPathCurveCount == 0
                    && pendingPathVertexCount == 4 && pendingPath?.isRect(nil) == true
                    && currentClipIsExact && currentClipPaths.allSatisfy { $0.path.isRect(nil) }
                    && currentFillAlpha >= 0.999 && !currentHasCompositedState
                let drawOrder = nextDrawOrder
                nextDrawOrder += 1
                rawVectorPrimitives.append(ExtractedVectorPrimitive(
                    rect: CGRect(x: bounds.origin.x, y: bounds.origin.y, width: max(1.0, bounds.width), height: max(1.0, bounds.height)),
                    curveCount: pendingPathCurveCount,
                    drawIndex: drawOrder,
                    isOpaqueRectFill: isOpaqueRectFill
                ))
            }
        }
        pendingPathRect = nil
        pendingPathBounds = nil
        pendingPathVertexCount = 0
        pendingPathCurveCount = 0
        pendingPath = nil
        pendingPathPointCount = 0
        pendingPathIsComplete = true
    }

    // Built exactly once and never mutated after publication. Callback state belongs to each scanner.
    nonisolated(unsafe) private static let operatorTable: CGPDFOperatorTableRef = {
        let table = CGPDFOperatorTableCreate()!

        // 'q': Save graphics state (push CTM, clip rect, and fill alpha)
        CGPDFOperatorTableSetCallback(table, "q") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            scannerInstance.ctmStack.append(scannerInstance.captureGraphicsState())
        }

        // 'Q': Restore graphics state (pop CTM, clip rect, and fill alpha; current path persists per PDF 1.7 Spec §8.4.2)
        CGPDFOperatorTableSetCallback(table, "Q") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            if let previous = scannerInstance.ctmStack.popLast() {
                scannerInstance.restoreGraphicsState(previous)
            }
            scannerInstance.pendingPathRect = nil
            scannerInstance.pendingPathBounds = nil
            scannerInstance.pendingPathCurveCount = 0
            scannerInstance.pendingPath = nil
            scannerInstance.pendingPathPointCount = 0
            scannerInstance.pendingPathIsComplete = true
        }

        // 'gs': ExtGState lookup to track non-stroking alpha (/ca), blend mode (/BM) and soft mask (/SMask)
        CGPDFOperatorTableSetCallback(table, "gs") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &namePtr), let namePtr else { return }
            let gsName = String(cString: namePtr)
            for resDict in scannerInstance.currentResourcesStack.reversed() {
                var extDict: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(resDict, "ExtGState", &extDict), let extDict {
                    var gsObj: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(extDict, gsName, &gsObj), let gsObj {
                        var ca: CGPDFReal = 1.0
                        if CGPDFDictionaryGetNumber(gsObj, "ca", &ca) {
                            scannerInstance.currentFillAlpha = ca
                        }

                        // A non-Normal blend mode makes the result depend on what is already behind.
                        var blendNamePtr: UnsafePointer<CChar>?
                        if CGPDFDictionaryGetName(gsObj, "BM", &blendNamePtr), let blendNamePtr {
                            let blend = String(cString: blendNamePtr)
                            if blend != "Normal" && blend != "Compatible" {
                                scannerInstance.currentHasCompositedState = true
                            }
                        } else {
                            // /BM may also be an array whose first entry is the mode; treat any array as composited
                            // unless it plainly reads as Normal, since we cannot prove opacity otherwise.
                            var blendArray: CGPDFArrayRef?
                            if CGPDFDictionaryGetArray(gsObj, "BM", &blendArray), let blendArray {
                                var firstName: UnsafePointer<CChar>?
                                if CGPDFArrayGetCount(blendArray) > 0,
                                   CGPDFArrayGetName(blendArray, 0, &firstName), let firstName {
                                    let blend = String(cString: firstName)
                                    if blend != "Normal" && blend != "Compatible" {
                                        scannerInstance.currentHasCompositedState = true
                                    }
                                } else {
                                    scannerInstance.currentHasCompositedState = true
                                }
                            }
                        }

                        // An ExtGState /SMask dictionary is a real soft mask; only the name /None clears one.
                        var softMaskDict: CGPDFDictionaryRef?
                        if CGPDFDictionaryGetDictionary(gsObj, "SMask", &softMaskDict), softMaskDict != nil {
                            scannerInstance.currentHasCompositedState = true
                        }
                        break
                    }
                }
            }
        }

        // 'cm': Concatenate transformation matrix to current CTM
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var a: CGPDFReal = 0, b: CGPDFReal = 0, c: CGPDFReal = 0, d: CGPDFReal = 0, tx: CGPDFReal = 0, ty: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &ty) &&
               CGPDFScannerPopNumber(scanner, &tx) &&
               CGPDFScannerPopNumber(scanner, &d) &&
               CGPDFScannerPopNumber(scanner, &c) &&
               CGPDFScannerPopNumber(scanner, &b) &&
               CGPDFScannerPopNumber(scanner, &a) {
                let matrix = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
                scannerInstance.currentCTM = matrix.concatenating(scannerInstance.currentCTM)
            }
        }

        // 're': Rectangle path operator
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0, w: CGPDFReal = 0, h: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &h) &&
               CGPDFScannerPopNumber(scanner, &w) &&
               CGPDFScannerPopNumber(scanner, &y) &&
               CGPDFScannerPopNumber(scanner, &x) {
                let rawRect = CGRect(x: x, y: y, width: w, height: h)
                scannerInstance.pendingPathRect = rawRect
                scannerInstance.pendingPathVertexCount += 4
                let transformed = rawRect.applying(scannerInstance.currentCTM).standardized
                if let existing = scannerInstance.pendingPathBounds {
                    scannerInstance.pendingPathBounds = existing.union(transformed)
                } else {
                    scannerInstance.pendingPathBounds = transformed
                }
                let ctm = scannerInstance.currentCTM
                scannerInstance.appendPendingPath { $0.addRect(rawRect, transform: ctm) }
            }
        }

        // 'h': Close the current subpath. Needed for exact clip paths; a polygon clip is almost
        // always closed with `h` before `W n`.
        CGPDFOperatorTableSetCallback(table, "h") { _, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            scannerInstance.appendPendingPath { path in
                if !path.isEmpty { path.closeSubpath() }
            }
        }

        // 'W' uses non-zero winding, 'W*' the even-odd rule, so each needs its own entry point.
        CGPDFOperatorTableSetCallback(table, "W") { _, info in
            guard let info = info else { return }
            Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue().applyPendingClip(isEvenOdd: false)
        }
        CGPDFOperatorTableSetCallback(table, "W*") { _, info in
            guard let info = info else { return }
            Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue().applyPendingClip(isEvenOdd: true)
        }

        // MARK: Text objects
        //
        // Tracked only closely enough to say whether a shown string painted anything and roughly
        // where it was: rendering mode, and the text and line matrices. Glyph advances are not
        // needed for that, so they are not tracked.

        func instance(_ info: UnsafeMutableRawPointer?) -> PDFImageScanner? {
            guard let info else { return nil }
            return Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
        }

        // 'BT': begin text object — both matrices reset to the identity.
        CGPDFOperatorTableSetCallback(table, "BT") { _, info in
            guard let s = instance(info) else { return }
            s.textMatrix = .identity
            s.lineMatrix = .identity
        }

        // 'Tr': set text rendering mode. 3 is invisible, 7 adds to the clip without painting.
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, info in
            guard let s = instance(info) else { return }
            var mode: CGPDFInteger = 0
            if CGPDFScannerPopInteger(scanner, &mode) {
                s.currentTextRenderMode = Int(mode)
            }
        }

        // 'Tm': set both matrices outright. Operands come off the stack in reverse.
        CGPDFOperatorTableSetCallback(table, "Tm") { scanner, info in
            guard let s = instance(info) else { return }
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0
            var c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else { return }
            let matrix = CGAffineTransform(
                a: CGFloat(a), b: CGFloat(b), c: CGFloat(c), d: CGFloat(d),
                tx: CGFloat(e), ty: CGFloat(f)
            )
            s.textMatrix = matrix
            s.lineMatrix = matrix
        }

        // 'TL': set leading, which 'T*' and '"' move by.
        CGPDFOperatorTableSetCallback(table, "TL") { scanner, info in
            guard let s = instance(info) else { return }
            var leading: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &leading) { s.textLeading = CGFloat(leading) }
        }

        // 'Td': move to the next line, offset from the current line's start.
        CGPDFOperatorTableSetCallback(table, "Td") { scanner, info in
            guard let s = instance(info) else { return }
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            s.translateLineMatrix(tx: CGFloat(tx), ty: CGFloat(ty))
        }

        // 'TD': as 'Td', and sets the leading to -ty.
        CGPDFOperatorTableSetCallback(table, "TD") { scanner, info in
            guard let s = instance(info) else { return }
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            s.textLeading = -CGFloat(ty)
            s.translateLineMatrix(tx: CGFloat(tx), ty: CGFloat(ty))
        }

        // 'T*': next line, by the leading.
        CGPDFOperatorTableSetCallback(table, "T*") { _, info in
            guard let s = instance(info) else { return }
            s.translateLineMatrix(tx: 0, ty: -s.textLeading)
        }

        // The text-showing operators: each records where it drew and whether it painted.
        let showCallback: CGPDFOperatorCallback = { _, info in
            instance(info)?.recordShownText()
        }
        CGPDFOperatorTableSetCallback(table, "Tj", showCallback)
        CGPDFOperatorTableSetCallback(table, "TJ", showCallback)

        // ' moves to the next line and then shows; " also sets word and character spacing.
        let showOnNextLineCallback: CGPDFOperatorCallback = { _, info in
            guard let s = instance(info) else { return }
            s.translateLineMatrix(tx: 0, ty: -s.textLeading)
            s.recordShownText()
        }
        CGPDFOperatorTableSetCallback(table, "'", showOnNextLineCallback)
        CGPDFOperatorTableSetCallback(table, "\"", showOnNextLineCallback)

        // Path-painting operators: record painted vector bounds and reset current path
        let strokePaintCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue().recordPathPaint(isFill: false)
        }
        let fillPaintCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue().recordPathPaint(isFill: true)
        }
        CGPDFOperatorTableSetCallback(table, "S", strokePaintCallback)
        CGPDFOperatorTableSetCallback(table, "s", strokePaintCallback)
        CGPDFOperatorTableSetCallback(table, "f", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "F", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "f*", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "B", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "B*", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "b", fillPaintCallback)
        CGPDFOperatorTableSetCallback(table, "b*", fillPaintCallback)

        // 'n': End path without filling or stroking (often follows W/W* clip setup)
        let pathNoOpEndCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            scannerInstance.pendingPathRect = nil
            scannerInstance.pendingPathBounds = nil
            scannerInstance.pendingPathVertexCount = 0
            scannerInstance.pendingPathCurveCount = 0
            scannerInstance.pendingPath = nil
            scannerInstance.pendingPathPointCount = 0
            scannerInstance.pendingPathIsComplete = true
        }
        CGPDFOperatorTableSetCallback(table, "n", pathNoOpEndCallback)

        // 'm': Begin a new subpath
        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y) && CGPDFScannerPopNumber(scanner, &x) {
                let pt = CGPoint(x: x, y: y).applying(scannerInstance.currentCTM)
                scannerInstance.expandPendingPathBounds(withPagePoint: pt)
                scannerInstance.appendPendingPath { $0.move(to: pt) }
            }
            scannerInstance.pendingPathRect = nil
            scannerInstance.pendingPathVertexCount += 1
        }

        // 'l': Straight segment to a point
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var x: CGPDFReal = 0, y: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y) && CGPDFScannerPopNumber(scanner, &x) {
                let pt = CGPoint(x: x, y: y).applying(scannerInstance.currentCTM)
                scannerInstance.expandPendingPathBounds(withPagePoint: pt)
                scannerInstance.appendPendingPath { path in
                    if path.isEmpty {
                        path.move(to: pt)
                    } else {
                        path.addLine(to: pt)
                    }
                }
            }
            scannerInstance.pendingPathRect = nil
            scannerInstance.pendingPathVertexCount += 1
        }

        // Cubic Bezier 'c': x1 y1 x2 y2 x3 y3 c
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var x1: CGPDFReal = 0, y1: CGPDFReal = 0, x2: CGPDFReal = 0, y2: CGPDFReal = 0, x3: CGPDFReal = 0, y3: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y3) && CGPDFScannerPopNumber(scanner, &x3) &&
               CGPDFScannerPopNumber(scanner, &y2) && CGPDFScannerPopNumber(scanner, &x2) &&
               CGPDFScannerPopNumber(scanner, &y1) && CGPDFScannerPopNumber(scanner, &x1) {
                let c1 = CGPoint(x: x1, y: y1).applying(scannerInstance.currentCTM)
                let c2 = CGPoint(x: x2, y: y2).applying(scannerInstance.currentCTM)
                let end = CGPoint(x: x3, y: y3).applying(scannerInstance.currentCTM)
                scannerInstance.expandPendingPathBounds(withPagePoint: c1)
                scannerInstance.expandPendingPathBounds(withPagePoint: c2)
                scannerInstance.expandPendingPathBounds(withPagePoint: end)
                scannerInstance.appendPendingPath { path in
                    if path.isEmpty { path.move(to: c1) }
                    path.addCurve(to: end, control1: c1, control2: c2)
                }
            }
            scannerInstance.pendingPathRect = nil
            scannerInstance.pendingPathVertexCount += 1
            scannerInstance.pendingPathCurveCount += 1
        }

        // Cubic Bezier 'v' and 'y' (4 number operands).
        // 'v': the current point doubles as the first control point.
        // 'y': the end point doubles as the second control point.
        CGPDFOperatorTableSetCallback(table, "v") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            scannerInstance.appendTwoPointCurve(from: scanner, secondControlIsFirstOperand: true)
        }
        CGPDFOperatorTableSetCallback(table, "y") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            scannerInstance.appendTwoPointCurve(from: scanner, secondControlIsFirstOperand: false)
        }

        // 'Do': Invoke named XObject resource
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info = info else { return }
            let scannerInstance = Unmanaged<PDFImageScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<CChar>?
            if CGPDFScannerPopName(scanner, &namePtr), let name = namePtr {
                let nameStr = String(cString: name)
                scannerInstance.handleDo(name: nameStr)
            }
        }

        return table
    }()

    public private(set) var rawImages: [ExtractedImage] = []
    public private(set) var rawVectorPrimitives: [ExtractedVectorPrimitive] = []
    /// True when the vector-primitive record was truncated, so absence of ink can no longer be proven.
    public private(set) var didReachVectorPrimitiveLimit: Bool = false
    private var nextDrawOrder: Int = 0
    /// The slice of graphics state `q` saves and `Q` restores.
    private struct SavedGraphicsState {
        let ctm: CGAffineTransform
        let clip: CGRect
        let clipVertices: Int
        let clipPaths: [ClipPath]
        let clipIsExact: Bool
        let fillAlpha: CGFloat
        let composited: Bool
        let textRenderMode: Int
    }

    private var ctmStack: [SavedGraphicsState] = []

    private func captureGraphicsState() -> SavedGraphicsState {
        SavedGraphicsState(
            ctm: currentCTM,
            clip: currentClipRect,
            clipVertices: currentClipVertexCount,
            clipPaths: currentClipPaths,
            clipIsExact: currentClipIsExact,
            fillAlpha: currentFillAlpha,
            composited: currentHasCompositedState,
            textRenderMode: currentTextRenderMode
        )
    }

    private func restoreGraphicsState(_ state: SavedGraphicsState) {
        currentCTM = state.ctm
        currentClipRect = state.clip
        currentClipVertexCount = state.clipVertices
        currentClipPaths = state.clipPaths
        currentClipIsExact = state.clipIsExact
        currentFillAlpha = state.fillAlpha
        currentHasCompositedState = state.composited
        currentTextRenderMode = state.textRenderMode
    }

    // MARK: - Invisible text

    /// Where a string was shown, and whether showing it painted anything.
    ///
    /// Only the baseline origin is recorded, not the extent: that is enough to say which visual
    /// line a string belongs to, and it avoids having to measure glyph advances here. Rendering
    /// mode 3 (invisible) and 7 (add to clip only) paint nothing — the layer an OCR pass leaves
    /// over a scanned page.
    public struct TextBaseline: Sendable {
        public let point: CGPoint
        public let paintsInk: Bool
    }

    public private(set) var textBaselines: [TextBaseline] = []

    /// Text rendering mode is graphics state, saved and restored by `q`/`Q`.
    fileprivate var currentTextRenderMode: Int = 0
    /// Text and line matrices, which are text-object state: `BT` resets them.
    fileprivate var textMatrix: CGAffineTransform = .identity
    fileprivate var lineMatrix: CGAffineTransform = .identity
    fileprivate var textLeading: CGFloat = 0

    fileprivate func recordShownText() {
        let origin = CGPoint(x: textMatrix.tx, y: textMatrix.ty).applying(currentCTM)
        guard origin.x.isFinite, origin.y.isFinite else { return }
        // Bounded: a pathological page must not be able to grow this without limit.
        guard textBaselines.count < 20_000 else { return }
        textBaselines.append(TextBaseline(
            point: origin,
            paintsInk: currentTextRenderMode != 3 && currentTextRenderMode != 7
        ))
    }

    fileprivate func translateLineMatrix(tx: CGFloat, ty: CGFloat) {
        lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix)
        textMatrix = lineMatrix
    }
    private var currentCTM: CGAffineTransform = .identity
    private var currentClipRect: CGRect = .null
    private var currentClipVertexCount: Int = 0
    private var currentFillAlpha: CGFloat = 1.0
    private var currentHasCompositedState: Bool = false
    /// Exact clip paths in force, in page space, innermost last.
    private var currentClipPaths: [ClipPath] = []
    /// False once any clip could not be captured exactly, so the set above is incomplete.
    private var currentClipIsExact: Bool = true
    /// The current path accumulated in page space, for exact clipping.
    private var pendingPath: CGMutablePath? = nil
    private var pendingPathPointCount: Int = 0
    private var pendingPathIsComplete: Bool = true
    private var pendingPathRect: CGRect? = nil
    private var pendingPathBounds: CGRect? = nil
    private var pendingPathVertexCount: Int = 0
    private var pendingPathCurveCount: Int = 0
    private var currentResourcesStack: [CGPDFDictionaryRef] = []
    private var currentStreamStack: [CGPDFContentStreamRef] = []
    private var currentFormPath: [String] = []
    private var formRecursionDepth: Int = 0

    public init() {}

    /// Looks up a named XObject stream across the current resources hierarchy
    private func findXObjectStream(name: String) -> (stream: CGPDFStreamRef, dict: CGPDFDictionaryRef)? {
        for resDict in currentResourcesStack.reversed() {
            var xobjs: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resDict, "XObject", &xobjs), let xo = xobjs {
                var stream: CGPDFStreamRef?
                if CGPDFDictionaryGetStream(xo, name, &stream), let s = stream,
                   let sDict = CGPDFStreamGetDictionary(s) {
                    return (s, sDict)
                }
            }
        }
        return nil
    }

    /// Handles XObject invocations via 'Do' operator
    private func handleDo(name: String) {
        guard let (stream, sDict) = findXObjectStream(name: name) else { return }

        var subtypePtr: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(sDict, "Subtype", &subtypePtr), let st = subtypePtr else { return }
        let subtype = String(cString: st)

        if subtype == "Image" {
            var rawW: CGPDFInteger = 0
            var rawH: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(sDict, "Width", &rawW)
            CGPDFDictionaryGetInteger(sDict, "Height", &rawH)

            // Skip 1D gradient stretch rasters (<= 2px wide or tall) used exclusively for CSS/gradient fills
            if (rawW > 0 && rawW <= 2) || (rawH > 0 && rawH <= 2) {
                return
            }

            var smaskStream: CGPDFStreamRef?
            var smaskDict: CGPDFDictionaryRef?
            let hasSMask = CGPDFDictionaryGetStream(sDict, "SMask", &smaskStream) || CGPDFDictionaryGetDictionary(sDict, "SMask", &smaskDict)
            var hasMatte = false
            if let smd = smaskDict ?? (smaskStream != nil ? CGPDFStreamGetDictionary(smaskStream!) : nil) {
                var matteArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(smd, "Matte", &matteArr) {
                    hasMatte = true
                }
            }

            // An explicit /Mask punches holes in the image: a stencil mask stream, or a colour-key
            // array naming ranges to drop. Either way the image is not opaque.
            var maskStream: CGPDFStreamRef?
            var maskArray: CGPDFArrayRef?
            let hasMask = CGPDFDictionaryGetStream(sDict, "Mask", &maskStream)
                || CGPDFDictionaryGetArray(sDict, "Mask", &maskArray)

            let p0 = CGPoint(x: 0, y: 0).applying(currentCTM)
            let p1 = CGPoint(x: 1, y: 0).applying(currentCTM)
            let p2 = CGPoint(x: 0, y: 1).applying(currentCTM)
            let p3 = CGPoint(x: 1, y: 1).applying(currentCTM)

            let minX = min(p0.x, p1.x, p2.x, p3.x)
            let maxX = max(p0.x, p1.x, p2.x, p3.x)
            let minY = min(p0.y, p1.y, p2.y, p3.y)
            let maxY = max(p0.y, p1.y, p2.y, p3.y)

            let w = maxX - minX
            let h = maxY - minY
            if w > 0.001 && h > 0.001 {
                let unclippedRect = CGRect(x: minX, y: minY, width: w, height: h)
                let visibleRect = unclippedRect.intersection(currentClipRect)
                guard !visibleRect.isNull, visibleRect.width >= 1, visibleRect.height >= 1 else { return }
                let drawOrder = nextDrawOrder
                nextDrawOrder += 1
                let isAxisAlignedUpright = currentCTM.a > 0 && currentCTM.d > 0
                    && abs(currentCTM.b) < 1e-3 && abs(currentCTM.c) < 1e-3
                rawImages.append(ExtractedImage(
                    name: name,
                    rect: visibleRect,
                    unclippedRect: unclippedRect,
                    hasSMask: hasSMask,
                    hasMatte: hasMatte,
                    hasMask: hasMask,
                    rawWidth: Int(rawW),
                    rawHeight: Int(rawH),
                    clipVertexCount: currentClipVertexCount,
                    drawIndex: drawOrder,
                    formPath: currentFormPath,
                    ctm: currentCTM,
                    isAxisAlignedUpright: isAxisAlignedUpright,
                    clipPaths: currentClipPaths,
                    clipIsExact: currentClipIsExact,
                    fillAlpha: currentFillAlpha,
                    hasCompositedState: currentHasCompositedState
                ))
            }
        } else if subtype == "Form" {
            guard formRecursionDepth < 10 else { return }
            guard let parentStream = currentStreamStack.last else { return }

            var formRes: CGPDFDictionaryRef?
            let nestedRes: CGPDFDictionaryRef
            if CGPDFDictionaryGetDictionary(sDict, "Resources", &formRes), let fr = formRes {
                nestedRes = fr
            } else if let lastRes = currentResourcesStack.last {
                nestedRes = lastRes
            } else {
                return
            }

            formRecursionDepth += 1
            currentFormPath.append(name)
            defer {
                currentFormPath.removeLast()
                formRecursionDepth -= 1
            }

            let savedState = captureGraphicsState()
            let savedPendingPath = pendingPathRect
            let savedPendingBounds = pendingPathBounds
            let savedPendingVertices = pendingPathVertexCount
            let savedPendingCurves = pendingPathCurveCount
            let savedPath = pendingPath
            let savedPointCount = pendingPathPointCount
            let savedPathComplete = pendingPathIsComplete
            let savedCTMStackCount = ctmStack.count
            let savedResourcesCount = currentResourcesStack.count

            pendingPathRect = nil
            pendingPathBounds = nil
            pendingPathVertexCount = 0
            pendingPathCurveCount = 0
            pendingPath = nil
            pendingPathPointCount = 0
            pendingPathIsComplete = true
            ctmStack.append(captureGraphicsState())
            currentResourcesStack.append(nestedRes)

            var matrixArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(sDict, "Matrix", &matrixArr), let mArr = matrixArr, CGPDFArrayGetCount(mArr) == 6 {
                var vals = [CGPDFReal](repeating: 0, count: 6)
                var ok = true
                for i in 0..<6 {
                    if !CGPDFArrayGetNumber(mArr, i, &vals[i]) {
                        ok = false
                        break
                    }
                }
                if ok {
                    let formMatrix = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
                    currentCTM = formMatrix.concatenating(currentCTM)
                }
            }

            var bboxArr: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(sDict, "BBox", &bboxArr), let bArr = bboxArr, CGPDFArrayGetCount(bArr) == 4 {
                var v0: CGPDFReal = 0, v1: CGPDFReal = 0, v2: CGPDFReal = 0, v3: CGPDFReal = 0
                if CGPDFArrayGetNumber(bArr, 0, &v0) &&
                   CGPDFArrayGetNumber(bArr, 1, &v1) &&
                   CGPDFArrayGetNumber(bArr, 2, &v2) &&
                   CGPDFArrayGetNumber(bArr, 3, &v3) {
                    let box = CGRect(x: v0, y: v1, width: v2 - v0, height: v3 - v1)
                    let formBBox = box.applying(currentCTM).standardized
                    currentClipRect = currentClipRect.intersection(formBBox)
                    var transform = currentCTM
                    let outline = CGPath(rect: box, transform: &transform)
                    if !outline.isRect(nil) {
                        currentClipPaths.append(ClipPath(path: outline, isEvenOdd: false))
                    }
                }
            }

            let formStream = CGPDFContentStreamCreateWithStream(stream, nestedRes, parentStream)
            currentStreamStack.append(formStream)
            let formScanner = CGPDFScannerCreate(formStream, Self.operatorTable, Unmanaged.passUnretained(self).toOpaque())
            CGPDFScannerScan(formScanner)
            CGPDFScannerRelease(formScanner)
            currentStreamStack.removeLast()
            CGPDFContentStreamRelease(formStream)

            while ctmStack.count > savedCTMStackCount {
                restoreGraphicsState(ctmStack.removeLast())
            }
            restoreGraphicsState(savedState)
            pendingPathRect = savedPendingPath
            pendingPathBounds = savedPendingBounds
            pendingPathVertexCount = savedPendingVertices
            pendingPathCurveCount = savedPendingCurves
            pendingPath = savedPath
            pendingPathPointCount = savedPointCount
            pendingPathIsComplete = savedPathComplete
            while currentResourcesStack.count > savedResourcesCount {
                currentResourcesStack.removeLast()
            }
        }
    }

    /// Resolves the Resources dictionary from a page or its parent tree nodes
    public static func getResources(from pageRef: CGPDFPage) -> CGPDFDictionaryRef? {
        guard let pageDict = pageRef.dictionary else { return nil }
        var res: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(pageDict, "Resources", &res), let r = res {
            return r
        }
        var current = pageDict
        var parent: CGPDFDictionaryRef?
        var visited = Set<CGPDFDictionaryRef>()
        while visited.insert(current).inserted, CGPDFDictionaryGetDictionary(current, "Parent", &parent), let p = parent {
            if CGPDFDictionaryGetDictionary(p, "Resources", &res), let r = res {
                return r
            }
            current = p
        }
        return nil
    }

    /// Scans a CGPDFPage directly and extracts raw bounding boxes of images in native PDF coordinates (bottom-left origin).
    public func scan(pageRef: CGPDFPage) -> [ExtractedImage] {
        rawImages.removeAll()
        rawVectorPrimitives.removeAll()
        didReachVectorPrimitiveLimit = false
        nextDrawOrder = 0

        // A page may legally have no content stream at all (a truly blank page). Core Graphics then
        // hands back no stream to scan, and going on would crash; there is nothing to find anyway.
        var contents: CGPDFObjectRef?
        guard let pageDictionary = pageRef.dictionary,
              CGPDFDictionaryGetObject(pageDictionary, "Contents", &contents) else {
            return []
        }

        ctmStack.removeAll()
        currentCTM = .identity
        currentClipRect = pageRef.getBoxRect(.mediaBox)
        currentClipVertexCount = 0
        currentClipPaths.removeAll()
        currentClipIsExact = true
        currentFillAlpha = 1.0
        currentHasCompositedState = false
        pendingPathRect = nil
        pendingPathBounds = nil
        pendingPathVertexCount = 0
        pendingPathCurveCount = 0
        pendingPath = nil
        pendingPathPointCount = 0
        pendingPathIsComplete = true
        currentResourcesStack.removeAll()
        currentStreamStack.removeAll()
        currentFormPath.removeAll()
        formRecursionDepth = 0

        if let res = Self.getResources(from: pageRef) {
            currentResourcesStack.append(res)
        }

        let contentStream = CGPDFContentStreamCreateWithPage(pageRef)
        currentStreamStack.append(contentStream)

        let scanner = CGPDFScannerCreate(contentStream, Self.operatorTable, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)

        currentStreamStack.removeLast()
        CGPDFContentStreamRelease(contentStream)

        // Cull XObject images that were permanently covered in paint order by a subsequent opaque fill mask
        // (prevents duplicate/ghost hotspots on previously masked PDFs).
        let mediaBox = pageRef.getBoxRect(.mediaBox)
        let mediaArea = max(1.0, mediaBox.width * mediaBox.height)
        let opaqueMasks = rawVectorPrimitives.filter {
            $0.isOpaqueRectFill && ($0.rect.width * $0.rect.height) < mediaArea * 0.80
        }
        if !opaqueMasks.isEmpty {
            rawImages.removeAll { img in
                let imgArea = max(1.0, img.rect.width * img.rect.height)
                return opaqueMasks.contains { mask in
                    guard mask.drawIndex > img.drawIndex else { return false }
                    let inter = mask.rect.intersection(img.rect)
                    guard !inter.isNull else { return false }
                    return (inter.width * inter.height) / imgArea >= 0.85
                }
            }
        }

        return rawImages
    }

    struct SampledPixelStats {
        let buckets: Int
        let stdDev: Double
        let hasVariableAlpha: Bool
        /// True when the sample came from a reduced-size JPEG decode instead of the full image.
        var usedReducedDecode: Bool = false
    }

    /// A small version of a JPEG image, decoded at reduced size straight from the PDF's stream.
    ///
    /// Telling a photo from a flat fill needs a couple of dozen pixels, not the whole picture. ImageIO can
    /// decode a JPEG at a fraction of its size for a fraction of the work, so plain JPEG images (most
    /// photos in slide decks) are sampled this way. Returns nil for anything else: other encodings, and
    /// images with a mask, whose transparency matters to the result and is only applied by the full decode.
    private static func reducedJPEGImage(pageRef: CGPDFPage, imageName: String, formPath: [String]? = nil) -> CGImage? {
        guard let resources = getResources(from: pageRef),
              let (stream, dict) = findImageStream(in: resources, name: imageName, formPath: formPath) else { return nil }

        var maskObject: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(dict, "SMask", &maskObject) || CGPDFDictionaryGetObject(dict, "Mask", &maskObject) {
            return nil
        }

        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format), format == .jpegEncoded,
              let source = CGImageSourceCreateWithData(data, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Samples a 24x24 sRGB grid in O(1) memory (~2.3 KB) to distinguish flat/gradient fills from real figures.
    static func samplePixelStats(pageRef: CGPDFPage, imageName: String, formPath: [String]? = nil) -> SampledPixelStats? {
        let reduced = reducedJPEGImage(pageRef: pageRef, imageName: imageName, formPath: formPath)
        let fullImage = (reduced == nil)
            ? extractNativeImage(from: pageRef, imageName: imageName, formPath: formPath)
            : nil
        guard let cg = reduced ?? fullImage,
              let stats = AcceleratedImageOps.channelStdDevAndAlphaStats(cg) else { return nil }
        return SampledPixelStats(
            buckets: stats.buckets,
            stdDev: stats.stdDev,
            hasVariableAlpha: stats.hasVariableAlpha,
            usedReducedDecode: reduced != nil
        )
    }

    // Compare facing edge pixels in image coordinates (top left). A low
    // difference alone would join unrelated panels with plain white margins.
    private struct BandEdges {
        let start: [UInt8]
        let end: [UInt8]

        init?(_ part: ExtractedImage, rows: Bool, page: CGPDFPage) {
            guard let image = extractNativeImage(from: page, imageName: part.name),
                  image.width == part.rawWidth, image.height == part.rawHeight else { return nil }
            let length = rows ? image.width : image.height
            let depth = rows ? image.height : image.width
            func line(_ index: Int) -> [UInt8]? {
                let rect = rows ? CGRect(x: 0, y: index, width: length, height: 1)
                                : CGRect(x: index, y: 0, width: 1, height: length)
                guard let strip = image.cropping(to: rect),
                      let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let ctx = CGContext(data: nil, width: strip.width, height: strip.height,
                                          bitsPerComponent: 8, bytesPerRow: strip.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let bytes = ctx.data else { return nil }
                ctx.draw(strip, in: CGRect(origin: .zero, size: rect.size))
                return Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: length * 4))
            }
            guard let first = line(0), let last = line(depth - 1) else { return nil }
            start = first
            end = last
        }

        func continues(into next: BandEdges) -> Bool {
            guard end.count == next.start.count else { return false }
            let pixels = end.count / 4
            var difference = 0
            var contrast = 0
            var outliers = 0
            for i in stride(from: 0, to: end.count, by: 4) {
                var delta = 0
                for channel in 0..<3 {
                    let j = i + channel
                    delta += abs(Int(end[j]) - Int(next.start[j]))
                    contrast += abs(Int(end[j]) - Int(end[(j + 4 * (pixels / 3)) % end.count]))
                }
                difference += delta
                if delta > 72 { outliers += 1 }
            }
            // Require a textured, spatially matched edge with few abrupt changes.
            return contrast > pixels * 36 && difference * 4 < contrast
                && difference <= pixels * 30 && outliers * 20 <= pixels
        }
    }

    private static func cleanTextCount(_ text: String?) -> Int {
        guard let text = text else { return 0 }
        return text.unicodeScalars.filter {
            $0.value != 0xFFFC && !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }.count
    }

    /// Scans a CGPDFPage directly and converts extracted bounding boxes into interactive Hotspots.
    /// Intelligently filters out PowerPoint text drop-shadows, WordArt raster slices, and thin decorative rules.
    public func scanImageHotspots(for pageRef: CGPDFPage, page: PDFPage? = nil, pageIndex: Int, mediaBox: CGRect) -> [Hotspot] {
        guard mediaBox.width > 0 && mediaBox.height > 0 else { return [] }
        return autoreleasepool {
            let extracted = scan(pageRef: pageRef)
            var statsCache: [String: SampledPixelStats] = [:]
            var failedStatsNames = Set<String>()

            func pixelStats(for name: String, formPath: [String] = []) -> SampledPixelStats? {
                let cacheKey = formPath.isEmpty ? name : "\(formPath.joined(separator: "/"))/\(name)"
                if let cached = statsCache[cacheKey] { return cached }
                if failedStatsNames.contains(cacheKey) { return nil }
                if let sampled = Self.samplePixelStats(pageRef: pageRef, imageName: name, formPath: formPath.isEmpty ? nil : formPath) {
                    statsCache[cacheKey] = sampled
                    return sampled
                }
                failedStatsNames.insert(cacheKey)
                return nil
            }

            struct CandidateImage {
                let name: String
                let placement: ExtractedImage
                var memberIndices: [Int]
                let canTile: Bool
                var normBox: CGRect
                var pdfRect: CGRect
                let hasSMask: Bool
                let hasMatte: Bool
                let clipVertexCount: Int
                var isCompositeSlice: Bool = false
                var sliceNames: [String] = []
                var sliceRects: [CGRect] = []
                var sliceNormHeights: [CGFloat] = []
                var pairedShadowNames: [String] = []
                var pairedShadowRects: [CGRect] = []
                var totalRawWidth: Int
                var totalRawHeight: Int
                let drawIndex: Int
                let formPath: [String]

                mutating func join(_ c2: CandidateImage, rows: Bool) {
                    normBox = normBox.union(c2.normBox)
                    pdfRect = pdfRect.union(c2.pdfRect)
                    isCompositeSlice = true
                    memberIndices.append(contentsOf: c2.memberIndices)
                    sliceNames.append(contentsOf: c2.sliceNames)
                    sliceRects.append(contentsOf: c2.sliceRects)
                    sliceNormHeights.append(contentsOf: c2.sliceNormHeights)
                    if rows {
                        totalRawWidth = max(totalRawWidth, c2.totalRawWidth)
                        let sum = totalRawHeight.addingReportingOverflow(c2.totalRawHeight)
                        totalRawHeight = sum.overflow ? Int.max : sum.partialValue
                    } else {
                        let sum = totalRawWidth.addingReportingOverflow(c2.totalRawWidth)
                        totalRawWidth = sum.overflow ? Int.max : sum.partialValue
                        totalRawHeight = max(totalRawHeight, c2.totalRawHeight)
                    }
                }
            }

            var candidates: [CandidateImage] = []
            for img in extracted {
                // Step 0 (Pre-merge): Filter PowerPoint font drop-shadows / text glows and wildly offscreen rasters.
                // Defer thin-rule/divider/min-size filters until AFTER Smart Slice Healer so photos sliced into thin strips (< 12pt) heal cleanly first.
                if let page = page {
                    let sel = page.selection(for: img.rect)
                    let rawStr = sel?.string ?? ""
                    let cleanText = rawStr.filter { $0.isLetter || $0.isNumber }

                    // PowerPoint shadow signature: monochrome preblended matte (/Matte) blur overlapping text.
                    // Multi-colored transparent diagrams exported with /Matte must NOT be discarded.
                    let isPowerPointShadow: Bool = {
                        guard img.hasMatte && cleanText.count >= 1 else { return false }
                        guard let st = pixelStats(for: img.name, formPath: img.formPath) else { return true }
                        return st.buckets <= 16 && st.stdDev < 0.085
                    }()
                    // Generic text shadow / glow raster: wide horizontal blur strip (aspect ratio > 2.5, height <= 40 pt) directly over vector text
                    let isFontShadow = img.hasSMask && img.rect.height <= 40.0 && (img.rect.width / max(1.0, img.rect.height) > 2.5) && cleanText.count >= 2

                    if isPowerPointShadow || isFontShadow {
                        continue
                    }
                }

                let nx = (img.rect.origin.x - mediaBox.origin.x) / mediaBox.width
                let ny = (mediaBox.height - (img.rect.origin.y - mediaBox.origin.y) - img.rect.height) / mediaBox.height
                let nw = img.rect.width / mediaBox.width
                let nh = img.rect.height / mediaBox.height
                let box = CGRect(x: nx, y: ny, width: nw, height: nh)

                let isOffscreen = box.origin.x < -0.10 || box.origin.y < -0.10 || box.origin.x > 1.10 || box.origin.y > 1.10
                if isOffscreen {
                    continue
                }

                candidates.append(CandidateImage(
                    name: img.name,
                    placement: img,
                    memberIndices: [candidates.count],
                    canTile: img.isAxisAlignedUpright && img.isFullyOpaque
                        && img.clipIsExact && img.clipPaths.allSatisfy { $0.path.isRect(nil) }
                        && !img.isVisiblyCropped && img.formPath.isEmpty,
                    normBox: box,
                    pdfRect: img.rect,
                    hasSMask: img.hasSMask,
                    hasMatte: img.hasMatte,
                    clipVertexCount: img.clipVertexCount,
                    isCompositeSlice: false,
                    sliceNames: [img.name],
                    sliceRects: [img.rect],
                    sliceNormHeights: [box.height],
                    totalRawWidth: img.rawWidth,
                    totalRawHeight: img.rawHeight,
                    drawIndex: img.drawIndex,
                    formPath: img.formPath
                ))
            }

            // 5. Smart Healer for Real Photos: Merge sliced image strips & 2D tile grids (even across distinct XObject names)
            var boxes = candidates
            var changed = boxes.count > 1
            var iterations = 0
            while changed && iterations < 20 {
                changed = false
                iterations += 1
                var newCandidates: [CandidateImage] = []
                var used = Array(repeating: false, count: boxes.count)

                for i in 0..<boxes.count {
                    if used[i] { continue }
                    var c1 = boxes[i]

                    for j in (i + 1)..<boxes.count {
                        if used[j] { continue }
                        let c2 = boxes[j]

                        // Strip stitching reads untransformed image streams from page resources.
                        // Never combine cropped, masked, skewed or nested placements that way.
                        guard c1.canTile && c2.canTile else { continue }
                        let a = c1.pdfRect
                        let b = c2.pdfRect
                        let tolerance: CGFloat = 0.25
                        let vertAlign = abs(a.minX - b.minX) <= tolerance && abs(a.maxX - b.maxX) <= tolerance
                        let vertTouch = min(abs(a.minY - b.maxY), abs(b.minY - a.maxY)) <= tolerance
                        let horizAlign = abs(a.minY - b.minY) <= tolerance && abs(a.maxY - b.maxY) <= tolerance
                        let horizTouch = min(abs(a.minX - b.maxX), abs(b.minX - a.maxX)) <= tolerance

                        if (vertAlign && vertTouch) || (horizAlign && horizTouch) {
                            c1.join(c2, rows: vertAlign && vertTouch)
                            used[j] = true
                            changed = true
                        }
                    }
                    used[i] = true
                    newCandidates.append(c1)
                }
                boxes = newCandidates
            }

            // On a short run, alignment and aspect alone cannot distinguish
            // panel boundaries from real cuts. Compare adjacent edges in
            // spatial order, but retain paint order for edit matching.
            var remainingBandPixels = 24_000_000
            func shortRun(_ pieces: [CandidateImage], rows: Bool) -> [CandidateImage] {
                let ordered = pieces.sorted {
                    rows ? $0.pdfRect.maxY > $1.pdfRect.maxY : $0.pdfRect.minX < $1.pdfRect.minX
                }
                var edges: [String: BandEdges] = [:]
                func sample(_ image: ExtractedImage) -> BandEdges? {
                    if let cached = edges[image.name] { return cached }
                    guard (8...6000).contains(image.rawWidth), (8...6000).contains(image.rawHeight),
                          image.rawWidth * image.rawHeight <= remainingBandPixels else { return nil }
                    remainingBandPixels -= image.rawWidth * image.rawHeight
                    let value = autoreleasepool { BandEdges(image, rows: rows, page: pageRef) }
                    edges[image.name] = value
                    return value
                }
                func continuous(_ a: ExtractedImage, _ b: ExtractedImage) -> Bool {
                    let distance = rows ? a.rect.minY - b.rect.maxY : b.rect.minX - a.rect.maxX
                    let offset = rows ? a.rect.minX - b.rect.minX : a.rect.minY - b.rect.minY
                    guard abs(distance) < 0.001, abs(offset) < 0.001, a.name != b.name,
                          rows ? a.rawWidth == b.rawWidth : a.rawHeight == b.rawHeight,
                          abs(CGFloat(b.rawWidth) - b.rect.width * CGFloat(a.rawWidth) / a.rect.width) < 0.1,
                          abs(CGFloat(b.rawHeight) - b.rect.height * CGFloat(a.rawHeight) / a.rect.height) < 0.1,
                          let before = sample(a), let after = sample(b) else { return false }
                    return before.continues(into: after)
                }
                var runs = [[ordered[0]]]
                for (previous, next) in zip(ordered, ordered.dropFirst()) {
                    if continuous(previous.placement, next.placement) {
                        runs[runs.count - 1].append(next)
                    } else {
                        runs.append([next])
                    }
                }
                return runs.map { run in
                    let painted = run.sorted { $0.drawIndex < $1.drawIndex }
                    var result = painted[0]
                    for part in painted.dropFirst() { result.join(part, rows: rows) }
                    return result
                }
            }

            boxes = boxes.flatMap { group -> [CandidateImage] in
                guard group.isCompositeSlice else { return [group] }
                let pieces = group.memberIndices.map { candidates[$0] }
                // A three-band figure can have a fourth, independent neighbor.
                // Leave two-dimensional grids on their existing path.
                if pieces.count <= 4 {
                    let rows = pieces.allSatisfy { abs($0.pdfRect.width - group.pdfRect.width) < 0.001 }
                    let columns = pieces.allSatisfy { abs($0.pdfRect.height - group.pdfRect.height) < 0.001 }
                    if rows || columns { return shortRun(pieces, rows: rows) }
                    if pieces.count < 4 { return pieces }
                }
                let first = group.placement
                let horizontalStrips = group.sliceRects.allSatisfy { $0.height * 5 <= $0.width }
                let verticalStrips = group.sliceRects.allSatisfy { $0.width * 5 <= $0.height }
                let grid = pieces.count >= 4 && pieces.allSatisfy { piece in
                    piece.pdfRect.width < group.pdfRect.width - 0.5
                        && piece.pdfRect.height < group.pdfRect.height - 0.5
                }
                guard horizontalStrips || verticalStrips || grid else { return pieces }
                let consistentPixels = pieces.allSatisfy { piece in
                    abs(CGFloat(piece.totalRawWidth) - piece.pdfRect.width * CGFloat(first.rawWidth) / first.rect.width) <= 1.5 &&
                    abs(CGFloat(piece.totalRawHeight) - piece.pdfRect.height * CGFloat(first.rawHeight) / first.rect.height) <= 1.5
                }
                return consistentPixels ? [group] : pieces
            }
            boxes.sort { $0.drawIndex < $1.drawIndex }

            // 5.5. Reject presentation template backgrounds & flat monochromatic fill canvases as unified units
            boxes = boxes.filter { c in
                if c.isCompositeSlice && (c.normBox.width >= 0.75 || c.normBox.height >= 0.75) {
                    var nameCounts: [String: Int] = [:]
                    for sliceName in c.sliceNames { nameCounts[sliceName, default: 0] += 1 }
                    if let mostRepeated = nameCounts.max(by: { $0.value < $1.value }),
                       mostRepeated.value >= 3,
                       let st = pixelStats(for: mostRepeated.key, formPath: c.formPath),
                       !st.hasVariableAlpha && st.stdDev < 0.03 {
                        return false
                    }

                    var flatHeight: CGFloat = 0
                    let totalHeight = c.sliceNormHeights.reduce(0, +)
                    for idx in 0..<c.sliceNames.count {
                        if let st = pixelStats(for: c.sliceNames[idx], formPath: c.formPath),
                           !st.hasVariableAlpha && st.buckets >= 1 && st.buckets <= 2 && st.stdDev < 0.015 {
                            flatHeight += c.sliceNormHeights[idx]
                        }
                    }
                    if totalHeight > 0 && (flatHeight / totalHeight) >= 0.35 {
                        return false
                    }
                } else if c.normBox.width >= 0.40 || c.normBox.height >= 0.40 {
                    if let st = pixelStats(for: c.name, formPath: c.formPath),
                       !st.hasVariableAlpha && st.buckets >= 1 && st.buckets <= 2 && st.stdDev < 0.015 {
                        return false
                    }
                }
                return true
            }

            // 5.75. Pair soft-masked drop-shadow XObjects with their primary figure so both move & delete together
            if boxes.count > 1 {
                var absorbedShadows = Set<Int>()
                for sIdx in boxes.indices {
                    let sCand = boxes[sIdx]
                    guard (sCand.hasSMask || sCand.hasMatte), !sCand.isCompositeSlice else { continue }
                    guard let st = pixelStats(for: sCand.name, formPath: sCand.formPath),
                          st.hasVariableAlpha && st.buckets <= 16 && st.stdDev < 0.085 else { continue }

                    let shadowArea = max(1.0, sCand.pdfRect.width * sCand.pdfRect.height)
                    var bestPrimaryIdx: Int? = nil
                    var bestPrimaryOverlap: CGFloat = 0

                    for pIdx in boxes.indices where pIdx != sIdx && !absorbedShadows.contains(pIdx) {
                        let pCand = boxes[pIdx]
                        guard pCand.formPath == sCand.formPath, pCand.drawIndex > sCand.drawIndex,
                              pCand.drawIndex - sCand.drawIndex <= 3 else { continue }
                        let primaryArea = max(1.0, pCand.pdfRect.width * pCand.pdfRect.height)
                        let expandedPrimary = pCand.pdfRect.insetBy(dx: -24.0, dy: -24.0)
                        guard expandedPrimary.intersects(sCand.pdfRect) else { continue }
                        let inter = sCand.pdfRect.intersection(pCand.pdfRect)
                        let interArea = inter.isNull ? 0 : inter.width * inter.height
                        let minArea = min(shadowArea, primaryArea)
                        let isUnderlayShadow = interArea / max(1.0, minArea) >= 0.72 && shadowArea <= primaryArea * 1.65
                        let isAdjacentEdgeShadow = shadowArea <= primaryArea * 0.35 &&
                            expandedPrimary.contains(CGPoint(x: sCand.pdfRect.midX, y: sCand.pdfRect.midY))
                        guard isUnderlayShadow || isAdjacentEdgeShadow else { continue }
                        // Prefer non-SMask or larger-color-variance primary image over another shadow
                        if isUnderlayShadow, sCand.hasSMask && !pCand.hasSMask || (primaryArea >= shadowArea * 0.65 && interArea > bestPrimaryOverlap) {
                            bestPrimaryOverlap = interArea
                            bestPrimaryIdx = pIdx
                        } else if isAdjacentEdgeShadow && bestPrimaryIdx == nil {
                            bestPrimaryIdx = pIdx
                        }
                    }

                    if let primaryIdx = bestPrimaryIdx {
                        boxes[primaryIdx].pairedShadowNames.append(sCand.name)
                        boxes[primaryIdx].pairedShadowRects.append(sCand.pdfRect)
                        absorbedShadows.insert(sIdx)
                    }
                }
                if !absorbedShadows.isEmpty {
                    boxes = boxes.enumerated().compactMap { absorbedShadows.contains($0.offset) ? nil : $0.element }
                }
            }

            // 6. Deduplicate overlapping boxes:
            // Omit an earlier placement only if later opaque rectangular ink covers it.
            var deduped: [CandidateImage] = []
            for i in 0..<boxes.count {
                var isCoveredByLater = false
                for j in (i + 1)..<boxes.count {
                    let later = boxes[j].placement
                    guard later.isFullyOpaque, later.clipIsExact, later.clipPaths.allSatisfy({ $0.path.isRect(nil) }),
                          case .axisAligned = later.pixelPlacement else { continue }
                    let b1 = boxes[i].normBox
                    let b2 = boxes[j].normBox
                    let inter = b1.intersection(b2)
                    if !inter.isNull {
                        let area1 = b1.width * b1.height
                        if area1 > 0 && (inter.width * inter.height / area1) > 0.99999 {
                            isCoveredByLater = true
                            break
                        }
                    }
                }
                if !isCoveredByLater {
                    deduped.append(boxes[i])
                }
            }

            // 7. Post-merge divider, resolution, ribbon & background filters on healed figures
            let cleanPageTextCount = Self.cleanTextCount(page?.string)

            var hotspots: [Hotspot] = deduped.compactMap { c in
                let isThinHDivider = (c.pdfRect.width / max(1.0, c.pdfRect.height) > 15.0) && c.pdfRect.height < 12.0
                let isThinVDivider = (c.pdfRect.height / max(1.0, c.pdfRect.width) > 15.0) && c.pdfRect.width < 12.0
                if isThinHDivider || isThinVDivider {
                    return nil
                }

                // Discard decorative vector-clipped gradient ribbons on un-sliced single shapes
                if !c.isCompositeSlice && c.clipVertexCount >= 6,
                   let st = pixelStats(for: c.name, formPath: c.formPath),
                   !st.hasVariableAlpha && st.buckets <= 10 && st.stdDev < 0.12 {
                    return nil
                }

                let isLargeCanvas = c.normBox.width >= 0.85 && c.normBox.height >= 0.85
                let isFullCover = c.normBox.width >= 0.94 && c.normBox.height >= 0.94
                let widthInInches = max(0.1, c.pdfRect.width / 72.0)
                let heightInInches = max(0.1, c.pdfRect.height / 72.0)
                let effectiveDPI = sqrt((Double(c.totalRawWidth) / widthInInches) * (Double(c.totalRawHeight) / heightInInches))
                let isLowResBg = (c.normBox.width >= 0.88 && c.normBox.height >= 0.88) && (effectiveDPI < 45.0) && !c.isCompositeSlice
                if isLowResBg {
                    return nil
                }

                let overlapTextCount: Int
                if isLargeCanvas, let page = page {
                    let insetRect = c.pdfRect.insetBy(dx: c.pdfRect.width * 0.04, dy: c.pdfRect.height * 0.04)
                    overlapTextCount = Self.cleanTextCount(page.selection(for: insetRect)?.string)
                } else {
                    overlapTextCount = 0
                }
                let isTextOverlaid = (cleanPageTextCount >= 60 && overlapTextCount >= 45)
                if isLargeCanvas && isTextOverlaid {
                    return nil
                }

                let isLegitFullBleed = isFullCover && !isTextOverlaid && (c.isCompositeSlice || effectiveDPI >= 50.0)
                guard Hotspot.isValidCandidate(c.normBox, allowFullBleed: isLegitFullBleed) else { return nil }
                var spot = Hotspot(
                    pageIndex: pageIndex,
                    x: c.normBox.origin.x,
                    y: c.normBox.origin.y,
                    width: c.normBox.size.width,
                    height: c.normBox.size.height,
                    kind: .image,
                    imageName: c.name,
                    sliceNames: c.isCompositeSlice ? c.sliceNames : nil,
                    sliceRects: c.isCompositeSlice ? c.sliceRects : nil,
                    pairedShadowNames: c.pairedShadowNames.isEmpty ? nil : c.pairedShadowNames,
                    pairedShadowRects: c.pairedShadowRects.isEmpty ? nil : c.pairedShadowRects,
                    drawIndex: c.drawIndex,
                    formPath: c.formPath.isEmpty ? nil : c.formPath,
                    isVectorGraphic: false
                )
                if !c.isCompositeSlice {
                    var paths: [ImageHitPath] = []
                    let img = c.placement
                    if case .arbitrary = img.pixelPlacement {
                        var transform = img.ctm
                        let outline = CGPath(rect: CGRect(x: 0, y: 0, width: 1, height: 1), transform: &transform)
                        if let local = ImageHitPath(path: outline, in: img.rect, evenOdd: false) {
                            paths.append(local)
                        }
                    }
                    for clip in img.clipPaths where !clip.path.isRect(nil) {
                        if let local = ImageHitPath(path: clip.path, in: img.rect, evenOdd: clip.isEvenOdd) {
                            paths.append(local)
                        }
                    }
                    if !paths.isEmpty { spot.imageHitPaths = paths }
                }
                return spot
            }

            // 8. Pure Vector Diagram Clustering (flowcharts, plots, chemical structures, vector drawings)
            let vectorHotspots = Self.detectVectorFigureHotspots(
                primitives: rawVectorPrimitives,
                mediaBox: mediaBox,
                page: page,
                pageIndex: pageIndex,
                existingRasterHotspots: hotspots
            )
            hotspots.append(contentsOf: vectorHotspots)
            return hotspots
        }
    }

    /// Clusters spatially adjacent painted PDF vector paths into diagram/figure hotspots
    /// while ignoring page background frames, flat divider rules, and plain text underlines.
    private static func detectVectorFigureHotspots(
        primitives: [ExtractedVectorPrimitive],
        mediaBox: CGRect,
        page: PDFPage?,
        pageIndex: Int,
        existingRasterHotspots: [Hotspot]
    ) -> [Hotspot] {
        guard primitives.count >= 3, mediaBox.width > 0, mediaBox.height > 0 else { return [] }

        struct VectorCluster {
            var pdfRect: CGRect
            var normRect: CGRect
            var primitiveCount: Int
            var curveCount: Int
        }

        var clusters: [VectorCluster] = []
        for prim in primitives {
            let nx = (prim.rect.origin.x - mediaBox.origin.x) / mediaBox.width
            let ny = (mediaBox.height - (prim.rect.origin.y - mediaBox.origin.y) - prim.rect.height) / mediaBox.height
            let nw = prim.rect.width / mediaBox.width
            let nh = prim.rect.height / mediaBox.height
            let box = CGRect(x: nx, y: ny, width: nw, height: nh)

            // Skip page-wide background fills, frames, and full-width thin underlines/dividers
            if box.width >= 0.85 && box.height >= 0.85 { continue }
            if box.width >= 0.70 && prim.rect.height <= 3.5 { continue }
            if box.height >= 0.70 && prim.rect.width <= 3.5 { continue }
            if box.origin.x < -0.05 || box.origin.y < -0.05 || box.maxX > 1.05 || box.maxY > 1.05 { continue }

            clusters.append(VectorCluster(
                pdfRect: prim.rect,
                normRect: box,
                primitiveCount: 1,
                curveCount: prim.curveCount
            ))
        }

        guard clusters.count >= 3 else { return [] }

        let gapX = 14.0 / mediaBox.width
        let gapY = 14.0 / mediaBox.height
        var changed = true
        var pass = 0
        while changed && pass < 16 {
            changed = false
            pass += 1
            var merged: [VectorCluster] = []
            var used = Array(repeating: false, count: clusters.count)
            for i in 0..<clusters.count {
                if used[i] { continue }
                var c1 = clusters[i]
                var innerChanged = true
                while innerChanged {
                    innerChanged = false
                    for j in (i + 1)..<clusters.count {
                        if used[j] { continue }
                        let c2 = clusters[j]
                        let expanded1 = c1.normRect.insetBy(dx: -gapX, dy: -gapY)
                        guard expanded1.intersects(c2.normRect) else { continue }
                        let candidateNorm = c1.normRect.union(c2.normRect)
                        // Prevent unrelated distant sections from coalescing into a page-covering box
                        if candidateNorm.width > 0.90 && candidateNorm.height > 0.90 { continue }
                        c1.normRect = candidateNorm
                        c1.pdfRect = c1.pdfRect.union(c2.pdfRect)
                        c1.primitiveCount += c2.primitiveCount
                        c1.curveCount += c2.curveCount
                        used[j] = true
                        changed = true
                        innerChanged = true
                    }
                }
                used[i] = true
                merged.append(c1)
            }
            clusters = merged
        }

        let rasterNormRects = existingRasterHotspots.map(\.normalizedRect)
        return clusters.compactMap { cluster in
            let isComplexVector = (cluster.curveCount >= 3 && cluster.primitiveCount >= 3) || cluster.primitiveCount >= 8
            guard isComplexVector else { return nil }
            guard Hotspot.isValidCandidate(cluster.normRect, allowFullBleed: false) else { return nil }
            if cluster.normRect.width >= 0.88 && cluster.normRect.height >= 0.88 { return nil }

            // Avoid duplicating areas already covered by raster hotspots
            let area = cluster.normRect.width * cluster.normRect.height
            if area > 0 {
                for r in rasterNormRects {
                    let inter = cluster.normRect.intersection(r)
                    if !inter.isNull && (inter.width * inter.height) / area > 0.50 {
                        return nil
                    }
                }
            }

            // Guard against shaded text callout boxes, rounded banners, and dense text tables
            if let page = page {
                let insetRect = cluster.pdfRect.insetBy(dx: min(4.0, cluster.pdfRect.width * 0.05), dy: min(4.0, cluster.pdfRect.height * 0.05))
                let textLen = Self.cleanTextCount(page.selection(for: insetRect.isNull ? cluster.pdfRect : insetRect)?.string)
                if textLen >= 30 || (textLen >= 16 && cluster.primitiveCount < 25) {
                    return nil
                }
            }

            return Hotspot(
                pageIndex: pageIndex,
                x: cluster.normRect.origin.x,
                y: cluster.normRect.origin.y,
                width: cluster.normRect.size.width,
                height: cluster.normRect.size.height,
                kind: .image,
                imageName: nil,
                sliceNames: nil,
                sliceRects: nil,
                isVectorGraphic: true
            )
        }
    }

    /// Resolves an XObject stream by walking `formPath` first (preventing `/Im0` name collisions across
    /// sibling Form XObjects), falling back to a recursive search only when `formPath` is absent.
    private static func findImageStream(
        in resDict: CGPDFDictionaryRef,
        name: String,
        formPath: [String]?
    ) -> (stream: CGPDFStreamRef, dict: CGPDFDictionaryRef)? {
        if let path = formPath, !path.isEmpty {
            var resStack: [CGPDFDictionaryRef] = [resDict]
            var walkedAll = true
            for formName in path {
                var foundFormRes: CGPDFDictionaryRef?
                var foundForm = false
                for candidateRes in resStack.reversed() {
                    var xobjs: CGPDFDictionaryRef?
                    guard CGPDFDictionaryGetDictionary(candidateRes, "XObject", &xobjs), let xo = xobjs else { continue }
                    var formStream: CGPDFStreamRef?
                    guard CGPDFDictionaryGetStream(xo, formName, &formStream),
                          let fs = formStream,
                          let fsDict = CGPDFStreamGetDictionary(fs) else { continue }
                    foundForm = true
                    var nestedRes: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(fsDict, "Resources", &nestedRes), let nr = nestedRes {
                        foundFormRes = nr
                    }
                    break
                }
                if !foundForm {
                    walkedAll = false
                    break
                }
                if let nr = foundFormRes {
                    resStack.append(nr)
                }
            }
            if walkedAll {
                for candidateRes in resStack.reversed() {
                    var xobjs: CGPDFDictionaryRef?
                    guard CGPDFDictionaryGetDictionary(candidateRes, "XObject", &xobjs), let xo = xobjs else { continue }
                    var stream: CGPDFStreamRef?
                    if CGPDFDictionaryGetStream(xo, name, &stream), let s = stream, let sDict = CGPDFStreamGetDictionary(s) {
                        return (s, sDict)
                    }
                }
            }
        }
        return findImageStreamRecursive(in: resDict, name: name)
    }

    /// Recursively looks up an XObject stream across Form XObject hierarchies
    private static func findImageStreamRecursive(in resDict: CGPDFDictionaryRef, name: String, depth: Int = 0) -> (stream: CGPDFStreamRef, dict: CGPDFDictionaryRef)? {
        guard depth < 6 else { return nil }
        var xobjs: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resDict, "XObject", &xobjs), let xo = xobjs else { return nil }
        var stream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(xo, name, &stream), let s = stream, let sDict = CGPDFStreamGetDictionary(s) {
            return (s, sDict)
        }

        final class SearchBox {
            var result: (stream: CGPDFStreamRef, dict: CGPDFDictionaryRef)?
            let target: String
            let d: Int
            init(target: String, d: Int) { self.target = target; self.d = d }
        }
        let box = SearchBox(target: name, d: depth + 1)
        CGPDFDictionaryApplyBlock(xo, { key, val, info in
            guard let info = info else { return true }
            let b = Unmanaged<SearchBox>.fromOpaque(info).takeUnretainedValue()
            if b.result != nil { return false }
            var subStream: CGPDFStreamRef?
            if CGPDFObjectGetValue(val, .stream, &subStream), let ss = subStream,
               let ssDict = CGPDFStreamGetDictionary(ss) {
                var subtypePtr: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(ssDict, "Subtype", &subtypePtr), let st = subtypePtr,
                   String(cString: st) == "Form" {
                    var formRes: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(ssDict, "Resources", &formRes), let fr = formRes {
                        if let found = findImageStreamRecursive(in: fr, name: b.target, depth: b.d) {
                            b.result = found
                            return false
                        }
                    }
                }
            }
            return true
        }, Unmanaged.passUnretained(box).toOpaque())
        return box.result
    }

    private static func readDecodeArray(from dict: CGPDFDictionaryRef) -> [CGFloat]? {
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "Decode", &arr), let a = arr else { return nil }
        let count = CGPDFArrayGetCount(a)
        guard count >= 2, count % 2 == 0 else { return nil }
        var vals: [CGFloat] = []
        vals.reserveCapacity(count)
        for idx in 0..<count {
            var num: CGPDFReal = 0
            guard CGPDFArrayGetNumber(a, idx, &num) else { return nil }
            vals.append(CGFloat(num))
        }
        return vals
    }

    /// A soft mask is coverage, with 255 meaning opaque. Quartz clipping
    /// accepts an ordinary 8-bit gray image, but ignores its Decode array
    /// and can silently skip a 16-bit clip. Materialize decoded coverage
    /// once for both clipping and matte recovery.
    private static func decodeSoftMask(_ stream: CGPDFStreamRef) -> CGImage? {
        guard let dict = CGPDFStreamGetDictionary(stream) else { return nil }
        var w: CGPDFInteger = 0, h: CGPDFInteger = 0, bits: CGPDFInteger = 8
        guard CGPDFDictionaryGetInteger(dict, "Width", &w),
              CGPDFDictionaryGetInteger(dict, "Height", &h),
              w > 0, h > 0, w <= 64_000_000 / h else { return nil }
        CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bits)
        guard [1, 2, 4, 8, 16].contains(bits) else { return nil }
        var decode: [CGFloat] = [0, 1]
        var object: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(dict, "Decode", &object) {
            guard let values = pdfNumberArray(in: dict, key: "Decode", count: 2),
                  values.allSatisfy({ $0.isFinite }), (values[1] - values[0]).isFinite else { return nil }
            decode = values
        }

        var format: CGPDFDataFormat = .raw
        guard let bytes = CGPDFStreamCopyData(stream, &format) else { return nil }
        let samples: Data
        if format == .jpegEncoded || format == .JPEG2000 {
            guard let source = CGImageSourceCreateWithData(bytes, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == w, image.height == h,
                  let gray = grayBuffer(from: image, width: w, height: h) else { return nil }
            samples = Data(gray)
            bits = 8
        } else {
            samples = bytes as Data
        }
        let row = (w * bits + 7) / 8
        guard samples.count >= row * h else { return nil }
        let coverage: Data
        if bits == 8 && decode == [0, 1] {
            coverage = samples
        } else {
            let maximum = (1 << bits) - 1
            let stride = (decode[1] - decode[0]) / CGFloat(maximum)
            var decoded = Data(count: w * h)
            samples.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                decoded.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                    for y in 0..<h {
                        for x in 0..<w {
                            let offset = y * row + x * bits / 8
                            let value: Int
                            if bits == 16 {
                                // PDF stores the most significant byte first.
                                value = (Int(raw[offset]) << 8) | Int(raw[offset + 1])
                            } else {
                                let shift = 8 - bits - (x * bits % 8)
                                value = (Int(raw[offset]) >> shift) & maximum
                            }
                            let alpha = min(1, max(0, decode[0] + CGFloat(value) * stride))
                            dest[y * w + x] = UInt8((alpha * 255).rounded())
                        }
                    }
                }
            }
            coverage = decoded
        }
        guard let provider = CGDataProvider(data: coverage as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Reads a fixed-length array of numbers from a PDF dictionary, or `nil` when it is absent
    /// or the wrong length, so the caller can apply the spec's default instead of a partial value.
    private static func pdfNumberArray(in dict: CGPDFDictionaryRef, key: String, count: Int) -> [CGFloat]? {
        var arrayRef: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, key, &arrayRef),
              let arrayRef,
              CGPDFArrayGetCount(arrayRef) == count else { return nil }
        var values: [CGFloat] = []
        values.reserveCapacity(count)
        for index in 0..<count {
            var value: CGPDFReal = 0
            guard CGPDFArrayGetNumber(arrayRef, index, &value) else { return nil }
            values.append(CGFloat(value))
        }
        return values
    }

    /// Builds the real calibrated space a `/CalRGB` or `/CalGray` entry describes, honouring its
    /// `/WhitePoint`, `/BlackPoint`, `/Gamma` and `/Matrix` instead of assuming sRGB or device gray.
    /// PDF 32000-1 §8.6.5.2–3 supplies the defaults used when an optional entry is missing.
    private static func resolveCalibratedColorSpace(
        from array: CGPDFArrayRef,
        isGray: Bool
    ) -> CGColorSpace? {
        guard CGPDFArrayGetCount(array) > 1 else { return nil }
        var calDict: CGPDFDictionaryRef?
        guard CGPDFArrayGetDictionary(array, 1, &calDict), let calDict else { return nil }

        // /WhitePoint is required; without it the entry is malformed and the caller should approximate.
        guard let whitePoint = pdfNumberArray(in: calDict, key: "WhitePoint", count: 3) else { return nil }
        let blackPoint = pdfNumberArray(in: calDict, key: "BlackPoint", count: 3) ?? [0, 0, 0]

        if isGray {
            var gamma: CGFloat = 1.0
            var gammaReal: CGPDFReal = 1.0
            if CGPDFDictionaryGetNumber(calDict, "Gamma", &gammaReal) {
                gamma = CGFloat(gammaReal)
            }
            return CGColorSpace(
                calibratedGrayWhitePoint: whitePoint, blackPoint: blackPoint, gamma: gamma
            )
        }

        let gamma = pdfNumberArray(in: calDict, key: "Gamma", count: 3) ?? [1, 1, 1]
        let matrix = pdfNumberArray(in: calDict, key: "Matrix", count: 9)
            ?? [1, 0, 0, 0, 1, 0, 0, 0, 1]
        return CGColorSpace(
            calibratedRGBWhitePoint: whitePoint, blackPoint: blackPoint, gamma: gamma, matrix: matrix
        )
    }

    private static func resolveBaseColorSpace(from obj: CGPDFObjectRef) -> (space: CGColorSpace, isCMYK: Bool)? {
        var namePtr: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(obj, .name, &namePtr), let csn = namePtr {
            let name = String(cString: csn)
            switch name {
            case "DeviceRGB":
                return (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), false)
            case "DeviceGray":
                return (CGColorSpaceCreateDeviceGray(), false)
            case "DeviceCMYK":
                return (CGColorSpaceCreateDeviceCMYK(), true)
            default:
                return nil
            }
        }
        var csArray: CGPDFArrayRef?
        guard CGPDFObjectGetValue(obj, .array, &csArray),
              let csa = csArray,
              CGPDFArrayGetCount(csa) > 0 else { return nil }
        var arrType: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(csa, 0, &arrType), let at = arrType else { return nil }
        let typeStr = String(cString: at)
        switch typeStr {
        case "DeviceRGB":
            return (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), false)
        case "CalRGB":
            // Honour the authored gamma, white point and matrix; only approximate if they are malformed.
            if let calibrated = resolveCalibratedColorSpace(from: csa, isGray: false) {
                return (calibrated, false)
            }
            return (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), false)
        case "DeviceGray":
            return (CGColorSpaceCreateDeviceGray(), false)
        case "CalGray":
            if let calibrated = resolveCalibratedColorSpace(from: csa, isGray: true) {
                return (calibrated, false)
            }
            return (CGColorSpaceCreateDeviceGray(), false)
        case "DeviceCMYK":
            return (CGColorSpaceCreateDeviceCMYK(), true)
        case "ICCBased":
            guard CGPDFArrayGetCount(csa) > 1 else { return nil }
            var iccStream: CGPDFStreamRef?
            guard CGPDFArrayGetStream(csa, 1, &iccStream),
                  let isStream = iccStream,
                  let isDict = CGPDFStreamGetDictionary(isStream) else { return nil }
            var numComps: CGPDFInteger = 3
            CGPDFDictionaryGetInteger(isDict, "N", &numComps)
            var iccFormat: CGPDFDataFormat = .raw
            if let iccData = CGPDFStreamCopyData(isStream, &iccFormat),
               let iccSpace = CGColorSpace(iccData: iccData),
               iccSpace.numberOfComponents == Int(numComps) {
                return (iccSpace, iccSpace.model == .cmyk)
            }
            switch numComps {
            case 1: return (CGColorSpaceCreateDeviceGray(), false)
            case 3: return (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), false)
            case 4: return (CGColorSpaceCreateDeviceCMYK(), true)
            default: return nil
            }
        default:
            // Bail out cleanly on Separation, DeviceN, Lab, Pattern so high-DPI Quartz rendering handles them accurately
            return nil
        }
    }

    /// Extracts native, full-resolution, unclipped CGImage directly from the PDF XObject stream.
    /// Supports DCTDecode (JPEG), JPXDecode (JPEG 2000), and FlateDecode / raw uncompressed bitmaps.
    public static func extractNativeImage(from pageRef: CGPDFPage, imageName: String, formPath: [String]? = nil) -> CGImage? {
        guard let resDict = getResources(from: pageRef) else { return nil }
        guard let (s, sDict) = findImageStream(in: resDict, name: imageName, formPath: formPath) else { return nil }

        // Avoid allocating a full desktop-sized bitmap just for a mobile thumbnail or sample.
        var columns: CGPDFInteger = 0
        var rows: CGPDFInteger = 0
        guard CGPDFDictionaryGetInteger(sDict, "Width", &columns),
              CGPDFDictionaryGetInteger(sDict, "Height", &rows),
              (1...8192).contains(columns), (1...8192).contains(rows),
              columns * rows <= 8_000_000 else { return nil }

        // Stencil /ImageMask bitmaps depend on graphics-state fill color; let Quartz render them natively
        var isImageMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(sDict, "ImageMask", &isImageMask), isImageMask != 0 {
            return nil
        }

        var format: CGPDFDataFormat = .raw
        guard let cfData = CGPDFStreamCopyData(s, &format) else { return nil }
        let data = cfData as Data
        let decodeArray = readDecodeArray(from: sDict)
        var maskStream: CGPDFStreamRef?
        var maskCGImage: CGImage?
        if CGPDFDictionaryGetStream(sDict, "SMask", &maskStream) {
            guard let maskStream, let decoded = decodeSoftMask(maskStream) else { return nil }
            maskCGImage = decoded
        }

        // Encoded JPEG / JPEG2000 streams: decode directly via ImageIO CGImageSource so EXIF DPI metadata
        // never shrinks point dimensions and inverted Adobe CMYK /Decode arrays are caught accurately.
        if format == .jpegEncoded || format == .JPEG2000 {
            if let dec = decodeArray, dec.count >= 2, dec[0] > dec[1] {
                // Non-standard inverted /Decode on JPEG/JP2 (e.g. Adobe inverted CMYK [1 0 1 0 1 0 1 0]):
                // defer to adaptive native-DPI Quartz rendering for exact color accuracy.
                return nil
            }
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let decodedCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            let baseCG = (decodedCG.colorSpace?.model == .cmyk)
                ? (Self.convertCMYKToSRGB(decodedCG) ?? decodedCG)
                : decodedCG
            guard let finalCG = Self.composeMasks(base: baseCG, imageDict: sDict, softMask: maskCGImage) else {
                return nil
            }
            return finalCG
        }

        // Raw raster construction for FlateDecode / uncompressed streams
        var width: CGPDFInteger = 0, height: CGPDFInteger = 0
        CGPDFDictionaryGetInteger(sDict, "Width", &width)
        CGPDFDictionaryGetInteger(sDict, "Height", &height)
        var bpc: CGPDFInteger = 8
        CGPDFDictionaryGetInteger(sDict, "BitsPerComponent", &bpc)
        let bpcInt = Int(bpc)
        guard width > 0, height > 0, [1, 2, 4, 8, 16].contains(bpcInt) else { return nil }

        var colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var isCMYK = false
        var isIndexed = false
        var csObj: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(sDict, "ColorSpace", &csObj), let cso = csObj {
            if let resolved = resolveBaseColorSpace(from: cso) {
                colorSpace = resolved.space
                isCMYK = resolved.isCMYK
            } else {
                var csArray: CGPDFArrayRef?
                var arrType: UnsafePointer<CChar>?
                if CGPDFObjectGetValue(cso, .array, &csArray),
                   let csa = csArray,
                   CGPDFArrayGetCount(csa) >= 4,
                   CGPDFArrayGetName(csa, 0, &arrType),
                   let at = arrType,
                   String(cString: at) == "Indexed" {
                    // PDF 1.7 Spec Section 8.6.6.3: [/Indexed base hival lookup]
                    var baseElem: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(csa, 1, &baseElem),
                          let be = baseElem,
                          let baseResolved = resolveBaseColorSpace(from: be) else {
                        return nil
                    }
                    let baseColorSpace = baseResolved.space
                    isCMYK = baseResolved.isCMYK

                    var hival: CGPDFInteger = 255
                    CGPDFArrayGetInteger(csa, 2, &hival)
                    guard hival >= 0 && hival <= 255 else { return nil }

                    var lookupTableData: Data?
                    var lookupStr: CGPDFStringRef?
                    var lookupStream: CGPDFStreamRef?
                    if CGPDFArrayGetString(csa, 3, &lookupStr), let ls = lookupStr {
                        let len = CGPDFStringGetLength(ls)
                        if let bytePtr = CGPDFStringGetBytePtr(ls) {
                            lookupTableData = Data(bytes: bytePtr, count: len)
                        }
                    } else if CGPDFArrayGetStream(csa, 3, &lookupStream), let lstr = lookupStream {
                        var lFormat: CGPDFDataFormat = .raw
                        if let lCfData = CGPDFStreamCopyData(lstr, &lFormat) {
                            lookupTableData = lCfData as Data
                        }
                    }

                    let neededTableBytes = (Int(hival) + 1) * baseColorSpace.numberOfComponents
                    guard let tableData = lookupTableData, tableData.count >= neededTableBytes else {
                        return nil
                    }
                    var builtIndexed: CGColorSpace?
                    tableData.withUnsafeBytes { rawBuf in
                        if let baseAddress = rawBuf.bindMemory(to: UInt8.self).baseAddress {
                            builtIndexed = CGColorSpace(indexedBaseSpace: baseColorSpace, last: Int(hival), colorTable: baseAddress)
                        }
                    }
                    guard let indexedCS = builtIndexed else { return nil }
                    colorSpace = indexedCS
                    isIndexed = true
                } else {
                    // Unsupported color space (Separation, DeviceN, Lab, etc.) — fall back to adaptive high-DPI Quartz render
                    return nil
                }
            }
        }

        let compCount = colorSpace.numberOfComponents
        let bpp = isIndexed ? bpcInt : (bpcInt * compCount)
        let bpr = (Int(width) * bpp + 7) / 8
        guard bpr > 0, data.count >= bpr * Int(height) else { return nil }

        // Apply /Decode array when it matches expected component count
        let validDecode: [CGFloat]? = {
            guard let dec = decodeArray else { return nil }
            let expectedPairs = isIndexed ? 1 : compCount
            return dec.count == expectedPairs * 2 ? dec : nil
        }()

        let bitmapInfo: CGBitmapInfo = (bpcInt == 16)
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Big.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let rawCg: CGImage?
        if let validDecode {
            rawCg = validDecode.withUnsafeBufferPointer { decPtr in
                CGImage(
                    width: Int(width),
                    height: Int(height),
                    bitsPerComponent: bpcInt,
                    bitsPerPixel: bpp,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo,
                    provider: provider,
                    decode: decPtr.baseAddress,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            }
        } else {
            rawCg = CGImage(
                width: Int(width),
                height: Int(height),
                bitsPerComponent: bpcInt,
                bitsPerPixel: bpp,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }
        guard let rawCg else { return nil }

        let rgbCG = isCMYK ? (Self.convertCMYKToSRGB(rawCg) ?? rawCg) : rawCg
        guard let finalCGImage = Self.composeMasks(base: rgbCG, imageDict: sDict, softMask: maskCGImage) else {
            return nil
        }
        return finalCGImage
    }

    /// Reads an `/SMask`'s `/Matte` array: the colour the base image's samples were pre-blended with.
    private static func readMatte(from imageDict: CGPDFDictionaryRef) -> [CGFloat]? {
        var smaskStream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(imageDict, "SMask", &smaskStream),
              let ms = smaskStream,
              let msDict = CGPDFStreamGetDictionary(ms) else { return nil }
        var matteArray: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(msDict, "Matte", &matteArray),
              let matteArray,
              CGPDFArrayGetCount(matteArray) > 0 else { return nil }
        var components: [CGFloat] = []
        for index in 0..<CGPDFArrayGetCount(matteArray) {
            var value: CGPDFReal = 0
            guard CGPDFArrayGetNumber(matteArray, index, &value) else { return nil }
            components.append(CGFloat(value))
        }
        return components
    }

    /// Renders any image into a straight (un-premultiplied) 8-bit sRGB RGBA buffer at its own size.
    private static func straightRGBABuffer(from image: CGImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, w * h <= 64_000_000 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? (bytes, w, h) : nil
    }

    /// Renders a single-channel image as 8-bit gray at a chosen size, used to bring a mask whose
    /// dimensions differ from the base image onto the base's pixel grid at high quality.
    private static func grayBuffer(from image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, width * height <= 64_000_000 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let ctx = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    /// Undoes `/Matte` pre-blending so the recovered colours are the real ones rather than colours
    /// already mixed toward the matte. PDF 32000-1 §11.6.5.3: stored `c' = m + a(c - m)`, so the
    /// original colour is `c = m + (c' - m) / a`, and where `a == 0` nothing is recoverable.
    private static func unpremultiplyMatte(
        base: CGImage,
        coverage: CGImage,
        matte: [CGFloat]
    ) -> CGImage? {
        guard let (rawColour, w, h) = straightRGBABuffer(from: base) else { return nil }
        var colour = rawColour
        guard let alphaBytes = grayBuffer(from: coverage, width: w, height: h) else { return nil }

        // The matte is given in the image's own colour space; only an RGB or gray matte is handled,
        // and a gray one is expanded so the arithmetic below is uniform.
        let matteRGB: [CGFloat]
        switch matte.count {
        case 1: matteRGB = [matte[0], matte[0], matte[0]]
        case 3: matteRGB = matte
        default: return nil
        }
        let matteBytes = matteRGB.map { UInt8(clamping: Int(($0 * 255).rounded())) }

        for pixel in 0..<(w * h) {
            let alphaByte = alphaBytes[pixel]
            let offset = pixel * 4
            if alphaByte == 0 {
                colour[offset] = 0
                colour[offset + 1] = 0
                colour[offset + 2] = 0
                colour[offset + 3] = 0
                continue
            }
            let alpha = CGFloat(alphaByte) / 255.0
            for channel in 0..<3 {
                let stored = CGFloat(colour[offset + channel]) / 255.0
                let m = CGFloat(matteBytes[channel]) / 255.0
                let straight = m + (stored - m) / alpha
                let clamped = min(max(straight, 0), 1)
                // Re-premultiply for Core Graphics, which expects premultiplied components.
                colour[offset + channel] = UInt8(clamping: Int((clamped * alpha * 255).rounded()))
            }
            colour[offset + 3] = alphaByte
        }

        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(colour) as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Applies, in order, `/Matte` un-premultiplication, the `/SMask` alpha, and any explicit
    /// `/Mask`. Returns `nil` when a mask is present but cannot be honoured exactly, so the caller
    /// defers to Quartz rendering instead of returning an image with its holes filled in.
    private static func composeMasks(
        base: CGImage,
        imageDict: CGPDFDictionaryRef,
        softMask: CGImage?
    ) -> CGImage? {
        var result = base

        if let softMask {
            if let matte = readMatte(from: imageDict) {
                // Pre-blended samples must be un-premultiplied, which also applies the alpha.
                guard let recovered = unpremultiplyMatte(
                    base: result, coverage: softMask, matte: matte
                ) else { return nil }
                result = recovered
            } else if let composed = applyAlphaMask(base: result, mask: softMask) {
                result = composed
            } else if let masked = result.masking(softMask) {
                result = masked
            } else {
                return nil
            }
        }

        // `applyExplicitMask` answers `nil` for "no /Mask present" and `.some(nil)` for
        // "present but not exactly reproducible".
        if let explicit = applyExplicitMask(to: result, imageDict: imageDict) {
            guard let masked = explicit else { return nil }
            result = masked
        }

        return result
    }

    /// Applies an explicit `/Mask`: either a 1-bit stencil stream, where a sample of 1 means the
    /// pixel is masked out, or a colour-key array giving per-component sample ranges to drop.
    /// Returns `nil` when the mask cannot be honoured exactly, so the caller defers to Quartz
    /// rather than handing back an image with the holes silently filled in.
    private static func applyExplicitMask(to base: CGImage, imageDict: CGPDFDictionaryRef) -> CGImage?? {
        var maskStream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(imageDict, "Mask", &maskStream), let ms = maskStream {
            guard let msDict = CGPDFStreamGetDictionary(ms) else { return .some(nil) }
            var isImageMask: CGPDFBoolean = 0
            CGPDFDictionaryGetBoolean(msDict, "ImageMask", &isImageMask)
            guard isImageMask != 0 else { return .some(nil) }

            var maskW: CGPDFInteger = 0, maskH: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(msDict, "Width", &maskW)
            CGPDFDictionaryGetInteger(msDict, "Height", &maskH)
            guard maskW > 0, maskH > 0 else { return .some(nil) }

            var maskFormat: CGPDFDataFormat = .raw
            guard let maskData = CGPDFStreamCopyData(ms, &maskFormat), maskFormat == .raw else {
                return .some(nil)
            }
            let bytesPerRow = (Int(maskW) + 7) / 8
            let maskBytes = maskData as Data
            guard maskBytes.count >= bytesPerRow * Int(maskH) else { return .some(nil) }

            // A stencil sample of 1 masks the pixel out, which matches Core Graphics' mask
            // convention; /Decode [1 0] reverses it.
            let decode = readDecodeArray(from: msDict)
            let inverted = (decode?.count ?? 0) >= 2 && decode![0] > decode![1]
            let decodeValues: [CGFloat] = inverted ? [1, 0] : [0, 1]

            guard let provider = CGDataProvider(data: maskBytes as CFData) else { return .some(nil) }
            let cgMask: CGImage? = decodeValues.withUnsafeBufferPointer { decodePtr in
                CGImage(
                    maskWidth: Int(maskW), height: Int(maskH), bitsPerComponent: 1, bitsPerPixel: 1,
                    bytesPerRow: bytesPerRow, provider: provider,
                    decode: decodePtr.baseAddress, shouldInterpolate: false
                )
            }
            guard let cgMask, let masked = base.masking(cgMask) else { return .some(nil) }
            return .some(masked)
        }

        var maskArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(imageDict, "Mask", &maskArray), let maskArray {
            // Colour-key masking is expressed in pre-decode sample values. Honour it only for the
            // plain 8-bit RGB and gray cases where the mapping to decoded bytes is direct.
            var bpc: CGPDFInteger = 8
            CGPDFDictionaryGetInteger(imageDict, "BitsPerComponent", &bpc)
            let count = CGPDFArrayGetCount(maskArray)
            guard bpc == 8, count == 2 || count == 6 else { return .some(nil) }

            var ranges: [Int] = []
            for index in 0..<count {
                var value: CGPDFInteger = 0
                guard CGPDFArrayGetInteger(maskArray, index, &value) else { return .some(nil) }
                ranges.append(Int(value))
            }

            guard let (rawColour, w, h) = straightRGBABuffer(from: base) else { return .some(nil) }
            var colour = rawColour
            let isGray = (count == 2)
            for pixel in 0..<(w * h) {
                let offset = pixel * 4
                let r = Int(colour[offset]), g = Int(colour[offset + 1]), b = Int(colour[offset + 2])
                let dropped: Bool
                if isGray {
                    dropped = r >= ranges[0] && r <= ranges[1]
                } else {
                    dropped = r >= ranges[0] && r <= ranges[1]
                        && g >= ranges[2] && g <= ranges[3]
                        && b >= ranges[4] && b <= ranges[5]
                }
                colour[offset + 3] = dropped ? 0 : 255
                if dropped {
                    colour[offset] = 0
                    colour[offset + 1] = 0
                    colour[offset + 2] = 0
                }
            }

            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let provider = CGDataProvider(data: Data(colour) as CFData),
                  let keyed = CGImage(
                    width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                    space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                  ) else { return .some(nil) }
            return .some(keyed)
        }

        // No /Mask at all.
        return nil
    }

    public static func applyAlphaMask(base: CGImage, mask: CGImage) -> CGImage? {
        let w = base.width
        let h = base.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        // The mask is scaled onto the base's pixel grid when their dimensions differ. Only the mask
        // is resampled — the base pixels are drawn one to one — so ask for the best quality.
        ctx.interpolationQuality = .high
        ctx.clip(to: rect, mask: mask)
        ctx.draw(base, in: rect)
        return ctx.makeImage()
    }

    /// Converts a CMYK CGImage to standard sRGB via Apple ColorSync
    public static func convertCMYKToSRGB(_ cmykImage: CGImage) -> CGImage? {
        let w = cmykImage.width
        let h = cmykImage.height
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: srgbSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.draw(cmykImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
