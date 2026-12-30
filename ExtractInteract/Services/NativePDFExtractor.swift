import Foundation
import CoreGraphics
import PDFKit
import AppKit
import ImageIO
import UniformTypeIdentifiers
import os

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

    private static let operatorTable: CGPDFOperatorTableRef = {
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
            ? extractNativeImage(from: pageRef, imageName: imageName, formPath: formPath)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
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
            guard let image = extractNativeImage(from: page, imageName: part.name)?.resolvedCGImage(),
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
                return (CGColorSpace(name: CGColorSpace.genericCMYK) ?? CGColorSpaceCreateDeviceCMYK(), true)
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
            return (CGColorSpace(name: CGColorSpace.genericCMYK) ?? CGColorSpaceCreateDeviceCMYK(), true)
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
            case 4: return (CGColorSpace(name: CGColorSpace.genericCMYK) ?? CGColorSpaceCreateDeviceCMYK(), true)
            default: return nil
            }
        default:
            // Bail out cleanly on Separation, DeviceN, Lab, Pattern so high-DPI Quartz rendering handles them accurately
            return nil
        }
    }

    /// Extracts native, full-resolution, unclipped NSImage directly from the PDF XObject stream.
    /// Supports DCTDecode (JPEG), JPXDecode (JPEG 2000), and FlateDecode / raw uncompressed bitmaps.
    public static func extractNativeImage(from pageRef: CGPDFPage, imageName: String, formPath: [String]? = nil) -> NSImage? {
        guard let resDict = getResources(from: pageRef) else { return nil }
        guard let (s, sDict) = findImageStream(in: resDict, name: imageName, formPath: formPath) else { return nil }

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
            return NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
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
        return NSImage(cgImage: finalCGImage, size: NSSize(width: Int(width), height: Int(height)))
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

    /// Finds the closest matching native image XObject name for a given PDF rectangle
    public static func findImageName(for pdfRect: CGRect, on pageRef: CGPDFPage, tolerance: CGFloat = 8.0) -> String? {
        let scanner = PDFImageScanner()
        let images = scanner.scan(pageRef: pageRef)
        var bestName: String?
        var bestOverlap: CGFloat = 0

        for img in images {
            let intersect = img.rect.intersection(pdfRect)
            if !intersect.isNull && !intersect.isEmpty {
                let overlapArea = intersect.width * intersect.height
                if overlapArea > bestOverlap {
                    bestOverlap = overlapArea
                    bestName = img.name
                }
            }
        }

        if bestName != nil {
            return bestName
        }

        var minDistance: CGFloat = .infinity
        for img in images {
            let dx = abs(img.rect.origin.x - pdfRect.origin.x)
            let dy = abs(img.rect.origin.y - pdfRect.origin.y)
            let dw = abs(img.rect.width - pdfRect.width)
            let dh = abs(img.rect.height - pdfRect.height)
            let dist = dx + dy + dw + dh
            if dist < minDistance && dist <= tolerance * 4 {
                minDistance = dist
                bestName = img.name
            }
        }

        return bestName
    }

    /// Transforms or crops an isolated native XObject image using its exact PDF `ctm` and visible clip rect
    /// WITHOUT ever calling `page.draw`, guaranteeing zero overlapping slide text bleed on rotated, mirrored,
    /// aspect-stretched, or rectangularly cropped figures (while preserving 100% native pixels on upright uncropped figures).
    public static func transformIsolatedNativeImage(
        _ nativeImage: NSImage,
        ctm: CGAffineTransform,
        visibleRect: CGRect,
        unclippedRect: CGRect,
        isAxisAlignedUpright: Bool,
        isVisiblyCropped: Bool,
        maxPixelEdge: CGFloat = NativePDFExtractor.RenderBudget.current.maxPixelEdge,
        maxTotalPixels: CGFloat = NativePDFExtractor.RenderBudget.current.maxTotalPixels
    ) -> NSImage? {
        guard let cgImage = nativeImage.resolvedCGImage(),
              cgImage.width > 0, cgImage.height > 0,
              visibleRect.width > 0.5, visibleRect.height > 0.5 else {
            return nil
        }

        let nativeAspect = CGFloat(cgImage.width) / max(1.0, CGFloat(cgImage.height))
        let unclippedAspect = unclippedRect.width / max(1.0, unclippedRect.height)
        let isAspectMatched = abs(nativeAspect - unclippedAspect) / max(nativeAspect, unclippedAspect) < 0.15

        // 1. Upright, uncropped, unstretched: return untouched native bitmap directly (zero resampling).
        if isAxisAlignedUpright && !isVisiblyCropped && isAspectMatched {
            return nativeImage
        }

        // 2. Upright, rectangularly cropped, unstretched: lossless pixel sub-crop with zero resampling or text bleed.
        if isAxisAlignedUpright && isVisiblyCropped && isAspectMatched,
           unclippedRect.width > 0.5, unclippedRect.height > 0.5 {
            let w = CGFloat(cgImage.width)
            let h = CGFloat(cgImage.height)
            let pxMinX = max(0, min(w - 1, ((visibleRect.minX - unclippedRect.minX) / unclippedRect.width) * w))
            let pxMaxX = max(pxMinX + 1, min(w, ((visibleRect.maxX - unclippedRect.minX) / unclippedRect.width) * w))
            // CGImage pixel origin is top-left while PDF rect origin is bottom-left.
            let pxMinY = max(0, min(h - 1, ((unclippedRect.maxY - visibleRect.maxY) / unclippedRect.height) * h))
            let pxMaxY = max(pxMinY + 1, min(h, ((unclippedRect.maxY - visibleRect.minY) / unclippedRect.height) * h))
            let cropRect = CGRect(
                x: floor(pxMinX),
                y: floor(pxMinY),
                width: max(1, ceil(pxMaxX) - floor(pxMinX)),
                height: max(1, ceil(pxMaxY) - floor(pxMinY))
            ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            if !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1,
               let cropped = cgImage.cropping(to: cropRect) {
                return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
            }
        }

        // 3. Rotated, mirrored, skewed, or non-uniformly stretched: render ONLY the isolated `cgImage`
        // under its exact PDF `ctm` into a clean transparent RGBA canvas at true native pixel density.
        let axisLenX = hypot(ctm.a, ctm.b)
        let axisLenY = hypot(ctm.c, ctm.d)
        let nativeDensity = max(
            CGFloat(cgImage.width) / max(1.0, axisLenX),
            CGFloat(cgImage.height) / max(1.0, axisLenY)
        )
        let vw = visibleRect.width
        let vh = visibleRect.height
        let budgetScale = max(1.0, min(maxPixelEdge / max(vw, vh), sqrt(maxTotalPixels / (vw * vh))))
        let scale = min(max(1.0, nativeDensity), budgetScale)
        let outW = max(1, Int((vw * scale).rounded()))
        let outH = max(1, Int((vh * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(outW) / vw, y: CGFloat(outH) / vh)
        ctx.translateBy(x: -visibleRect.minX, y: -visibleRect.minY)
        ctx.concatenate(ctm)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        guard let outCG = ctx.makeImage() else { return nil }
        return NSImage(cgImage: outCG, size: NSSize(width: outCG.width, height: outCG.height))
    }
}

// MARK: - Native PDF Extractor & Hotspot Manager

/// Native Apple framework engine for PDF inspection, on-demand hotspot extraction,
/// 3× Retina supersampling, and zero-dependency image dumping.
///
/// Not tied to the main actor. The methods are safe to call from any thread as long as the page's
/// document is used by one thread at a time; background work must therefore go through
/// `PDFBackgroundDocument`, which owns a second copy of the document for exactly that.
nonisolated public final class NativePDFExtractor: @unchecked Sendable {
    public static let shared = NativePDFExtractor()
    
    func discardImagePreviews() { extractedImageCache.removeAllObjects() }

    private let extractedImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 40
        cache.totalCostLimit = 80 * 1024 * 1024 // 80 MB limit to protect Unified Memory
        return cache
    }()

    /// Lossless in-memory metadata accompanying a figure copied inside ExtractInteract so pasting
    /// onto another slide or document preserves 100% native pixels, original PDF point dimensions,
    /// and matching slide coordinates without 72-DPI `.pdf` re-rasterization.
    public struct CopiedFigurePayload: @unchecked Sendable {
        public let cgImage: CGImage
        public let pdfPointSize: CGSize?
        /// Normalized center `(0...1, 0...1)` in bottom-left PDF `mediaBox` space.
        public let normalizedCenter: CGPoint?
        public let sourcePageIndex: Int?
        public let sourceDocumentURL: URL?
        public let pasteboardChangeCount: Int
    }

    /// Kept alive while its image is the clipboard's content.
    private var clipboardProvider: LazyClipboardImageProvider?
    private var clipboardPayload: CopiedFigurePayload?
    private var clipboardChangeCount: Int = -1
    private var clipboardGeneration: Int = 0
    private let clipboardLock = NSLock()
    fileprivate static let clipboardStagingQueue = DispatchQueue(
        label: "app.extractinteract.ExtractInteract.ClipboardStaging",
        qos: .userInitiated
    )

    /// Dedicated 1-file staging folder under Library/Caches so Finder never crawls shared $TMPDIR.
    public static var defaultClipboardDirectory: URL {
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return caches.appendingPathComponent("ExtractInteract/Clipboard", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractClipboard", isDirectory: true)
    }

    private init() {}

    /// Detects high-resolution visual figure hotspots on the given PDF page using native Quartz content scanning.
    @concurrent
    public func detectPageImageHotspots(for page: PDFPage, pageIndex: Int) async -> [Hotspot] {
        imageHotspots(for: page, pageIndex: pageIndex)
    }

    /// Synchronous form of `detectPageImageHotspots`, for callers that already run off the main thread.
    public func imageHotspots(for page: PDFPage, pageIndex: Int) -> [Hotspot] {
        let mediaBox = page.bounds(for: .mediaBox)
        guard mediaBox.width > 0 && mediaBox.height > 0 else { return [] }
        guard let pageRef = NativePDFPage.effectivePageRef(for: page) else { return [] }

        let scanner = PDFImageScanner()
        return scanner.scanImageHotspots(for: pageRef, page: page, pageIndex: pageIndex, mediaBox: mediaBox)
    }

    private func imageCacheKey(for hotspot: Hotspot, on page: PDFPage, forceRetinaCrop: Bool) -> NSString? {
        // Shared previews can outlive the viewer while other windows stay open.
        guard let doc = page.document, !doc.isEncrypted, !doc.isLocked else { return nil }
        let rev = NativePDFPage.liveRevision(for: page)
        return "\(ObjectIdentifier(page))_rev\(rev)_\(page.rotation)_\(hotspot.id)_\(forceRetinaCrop ? "crop" : "native")" as NSString
    }

    private func imageCacheCost(for image: NSImage, forceRetinaCrop: Bool) -> Int {
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
            return max(1, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        let mult = forceRetinaCrop ? 9 : 1
        return max(1, Int(image.size.width * image.size.height * 4) * mult)
    }

    /// Returns true if the extracted image for `hotspot` on `page` is already warm in cache.
    public func hasCachedImage(for hotspot: Hotspot, on page: PDFPage, forceRetinaCrop: Bool = false) -> Bool {
        guard let key = imageCacheKey(for: hotspot, on: page, forceRetinaCrop: forceRetinaCrop) else { return false }
        return extractedImageCache.object(forKey: key) != nil
    }

    /// Inserts an image pre-extracted off the main thread into `extractedImageCache` under the main page's key.
    public func seedCachedImage(_ image: NSImage, for hotspot: Hotspot, on page: PDFPage, forceRetinaCrop: Bool = false) {
        guard let key = imageCacheKey(for: hotspot, on: page, forceRetinaCrop: forceRetinaCrop) else { return }
        let cost = imageCacheCost(for: image, forceRetinaCrop: forceRetinaCrop)
        extractedImageCache.setObject(image, forKey: key, cost: cost)
    }

    /// Extracts full-resolution native image for a given hotspot, or falls back to 3× Retina vector supersampling.
    /// When `forceRetinaCrop` is true, bypasses raw XObject container extraction to preserve lecturer vector arrows, circles, and annotations.
    public func extractImage(for hotspot: Hotspot, on page: PDFPage, forceRetinaCrop: Bool = false) -> NSImage? {
        let cacheKey = imageCacheKey(for: hotspot, on: page, forceRetinaCrop: forceRetinaCrop)
        if let cacheKey, let cached = extractedImageCache.object(forKey: cacheKey) {
            return cached
        }

        func remember(_ image: NSImage, crop: Bool = false) {
            guard let cacheKey else { return }
            extractedImageCache.setObject(image, forKey: cacheKey, cost: imageCacheCost(for: image, forceRetinaCrop: crop))
        }

        let pageBounds = page.bounds(for: .mediaBox)
        let intrinsicRect = hotspot.pdfRect(in: pageBounds)
        let effectiveRef = NativePDFPage.effectivePageRef(for: page)

        // 1. Native Sliced Image Stitching: If figure was formed by healed slices, stitch their native XObject streams directly!
        // This guarantees 100% native pixel quality, zero page screenshot fallback, zero white margin bleed, and zero obstruction by overlapping foreground elements.
        if !forceRetinaCrop, hotspot.kind == .image, !hotspot.isVectorGraphic,
           let pageRef = effectiveRef, let slices = hotspot.sliceNames, slices.count > 1 {
            if let stitched = Self.stitchNativeSlices(sliceNames: slices, sliceRects: hotspot.sliceRects, on: pageRef) {
                let finalImage: NSImage
                let quarterTurnsCW = (((page.rotation % 360) + 360) % 360) / 90
                if quarterTurnsCW != 0,
                   let cg = stitched.resolvedCGImage(),
                   let oriented = Self.permutedImage(cg, quarterTurns: (4 - quarterTurnsCW) % 4, mirrored: false) {
                    let orientedSize = (quarterTurnsCW % 2 == 1)
                        ? NSSize(width: stitched.size.height, height: stitched.size.width)
                        : stitched.size
                    finalImage = Self.pixelExactImage(oriented, size: orientedSize)
                } else {
                    finalImage = stitched
                }
                remember(finalImage)
                return finalImage
            }
        }

        // 2. The authentic-source engine: the figure's own decoded pixels, with a quarter turn or a
        // mirror applied as a pure permutation, an arbitrary rotation resampled once straight from
        // those pixels, and `/SMask`, `/Mask` and `/Matte` composited as the file specifies.
        //
        // "Copy Authentic Image" asks for the layer, so the clip is ignored and a stretched
        // placement is left at its own aspect — the opposite of the `s` snip, which is WYSIWYG.
        // That is what finally gives a figure under a non-rectangular clip its real pixels instead
        // of a page render with its neighbours' text baked into the margins.
        if !forceRetinaCrop, hotspot.kind == .image, !hotspot.isVectorGraphic,
           (hotspot.sliceNames?.count ?? 0) <= 1,
           let source = authenticFigureSource(for: hotspot, on: page),
           // A crop means the figure is the visible rectangle; a shaped clip means it is the whole
           // image. Either way the clip itself is not re-applied: the result is a plain rectangle
           // of authentic pixels.
           let authentic = authenticCrop(
               from: source,
               region: Self.clipOnlyCrops(source.clipPaths) ? source.visibleRect : source.placedRect,
               on: page,
               respectClip: false,
               matchPlacedAspect: false
           ) {
            remember(authentic)
            return authentic
        }

        // 3. The older isolated-XObject path, kept as the step between the engine above and a page
        // render: it still handles a figure the engine could not resolve a placement for.
        if !forceRetinaCrop, hotspot.kind == .image, !hotspot.isVectorGraphic,
           (hotspot.sliceNames?.count ?? 0) <= 1, let pageRef = effectiveRef {
            let scanned = PDFImageScanner().scan(pageRef: pageRef)
            if let info = Self.matchExtractedImage(for: hotspot, intrinsicRect: intrinsicRect, in: scanned),
               info.clipVertexCount <= 4,
               let nativeImg = PDFImageScanner.extractNativeImage(from: pageRef, imageName: info.name, formPath: info.formPath) {
                let pageTransform = page.transform(for: .mediaBox)
                let effCTM = info.ctm.concatenating(pageTransform)
                let effVisible = info.rect.applying(pageTransform).standardized
                let effUnclipped = info.unclippedRect.applying(pageTransform).standardized
                let effUpright = effCTM.a > 0 && effCTM.d > 0
                    && abs(effCTM.b) < 1e-3 && abs(effCTM.c) < 1e-3
                if let isolated = PDFImageScanner.transformIsolatedNativeImage(
                    nativeImg,
                    ctm: effCTM,
                    visibleRect: effVisible,
                    unclippedRect: effUnclipped,
                    isAxisAlignedUpright: effUpright,
                    isVisiblyCropped: info.isVisiblyCropped
                ) {
                    remember(isolated)
                    return isolated
                }
            }
        }

        // 4. Adaptive High-DPI Quartz Rendering Fallback: matches the true native pixel density of embedded
        // figures inside `intrinsicRect` (up to 4096px edge / 16 MP cap) with full color & CTM fidelity.
        let transform = page.transform(for: .mediaBox)
        let visualCropRect = intrinsicRect.applying(transform).standardized
        let adaptiveScale = optimalRenderScale(for: intrinsicRect, on: page, minimumScale: 3.0)
        let rendered = renderRetinaCrop(page: page, visualCropRect: visualCropRect, scale: adaptiveScale)
        remember(rendered, crop: true)
        return rendered
    }

    /// A raw copy must resolve a specific placement. Never substitute a page render.
    public func extractRawNativeXObject(for hotspot: Hotspot, on page: PDFPage) -> NSImage? {
        guard let source = authenticFigureSource(for: hotspot, on: page),
              let pageRef = NativePDFPage.effectivePageRef(for: page) else { return nil }
        return PDFImageScanner.extractNativeImage(from: pageRef, imageName: source.imageName, formPath: source.formPath)
    }

    private static func matchExtractedImage(
        for hotspot: Hotspot,
        intrinsicRect: CGRect,
        in scanned: [PDFImageScanner.ExtractedImage]
    ) -> PDFImageScanner.ExtractedImage? {
        let candidates = scanned.filter { img in
            let overlap = img.rect.intersection(intrinsicRect)
            guard !overlap.isEmpty else { return false }
            if let targetName = hotspot.imageName, img.name != targetName { return false }
            if let path = hotspot.formPath, !path.isEmpty, img.formPath != path { return false }
            return true
        }
        if let drawIdx = hotspot.drawIndex,
           let byDraw = candidates.first(where: { $0.drawIndex == drawIdx }) {
            return byDraw
        }
        return candidates.max { a, b in
            let ia = a.rect.intersection(intrinsicRect)
            let ib = b.rect.intersection(intrinsicRect)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        }
    }

    /// Computes an optimal rendering scale for `pdfRect` on `page` so Snip (`S`) and fallback figure renders
    /// match the true native pixel density of any embedded high-resolution images inside the region,
    /// while staying within a safe pixel budget (`maxPixelEdge` and `maxTotalPixels`).
    /// Pass `scannedImages` when the page has already been scanned, so a single pass serves both the
    /// authentic-source decision and this scale choice instead of scanning the page twice.
    public func optimalRenderScale(
        for pdfRect: CGRect,
        on page: PDFPage,
        minimumScale: CGFloat = 3.0,
        viewportScale: CGFloat = 1.0,
        maxPixelEdge: CGFloat = NativePDFExtractor.RenderBudget.current.maxPixelEdge,
        maxTotalPixels: CGFloat = NativePDFExtractor.RenderBudget.current.maxTotalPixels,
        scannedImages: [PDFImageScanner.ExtractedImage]? = nil
    ) -> CGFloat {
        let visualRect = pdfRect.applying(page.transform(for: .mediaBox)).standardized
        let vw = max(1.0, visualRect.width)
        let vh = max(1.0, visualRect.height)

        var nativeDensity: CGFloat = 0
        let images: [PDFImageScanner.ExtractedImage]? = scannedImages
            ?? NativePDFPage.effectivePageRef(for: page).map { PDFImageScanner().scan(pageRef: $0) }
        if let images {
            for img in images {
                let inter = img.rect.intersection(pdfRect)
                if !inter.isNull && !inter.isEmpty {
                    nativeDensity = max(nativeDensity, img.nativePixelsPerPoint)
                }
            }
        }

        let desired = min(12.0, max(minimumScale, viewportScale, nativeDensity))
        let maxByEdge = maxPixelEdge / max(vw, vh)
        let maxByArea = sqrt(maxTotalPixels / (vw * vh))
        let budgetCeiling = max(1.0, min(maxByEdge, maxByArea))
        return max(1.0, min(desired, budgetCeiling))
    }

    // MARK: - Authentic Source Resolution (embedded pixels, never a picture of the page)

    /// One embedded image XObject that provably supplies every pixel of a requested region.
    struct AuthenticCropSource: Sendable {
        let imageName: String
        let formPath: [String]
        /// Full unclipped page-space rect the image XObject occupies.
        let placedRect: CGRect
        /// The part of that rect the clips in force actually leave visible.
        let visibleRect: CGRect
        let rawWidth: Int
        let rawHeight: Int
        let drawIndex: Int
        /// The exact placement matrix, which maps the unit square onto `placedRect`.
        let ctm: CGAffineTransform
        /// How the pixel grid sits against the page axes.
        let placement: PDFImageScanner.PixelPlacement
        /// Clip paths in force, in page space.
        let clipPaths: [PDFImageScanner.ClipPath]

        /// Pixels per point along the page axis the image's own width runs along.
        var densityAlongWidth: CGFloat {
            let span = max(abs(ctm.a), abs(ctm.b))
            guard rawWidth > 0, span > 0.01 else { return 0 }
            return CGFloat(rawWidth) / span
        }

        /// Pixels per point along the page axis the image's own height runs along.
        var densityAlongHeight: CGFloat {
            let span = max(abs(ctm.c), abs(ctm.d))
            guard rawHeight > 0, span > 0.01 else { return 0 }
            return CGFloat(rawHeight) / span
        }

        var nativePixelsPerPoint: CGFloat { max(densityAlongWidth, densityAlongHeight) }

        /// True when the placement scales the image differently along its two axes, so its own
        /// pixels no longer match the shape it occupies on the page.
        var isStretched: Bool {
            let dx = densityAlongWidth
            let dy = densityAlongHeight
            guard dx > 0, dy > 0 else { return false }
            return abs(dx - dy) / max(dx, dy) > 0.02
        }
    }

    /// Everything one content-stream pass knows about where a page paints ink, so the authentic-source
    /// decision and the fallback's scale choice can share a single scan.
    struct PageInkScan: Sendable {
        let images: [PDFImageScanner.ExtractedImage]
        let vectorPrimitives: [PDFImageScanner.ExtractedVectorPrimitive]
        /// True when the vector record was truncated, so absence of ink can no longer be proven.
        let didReachVectorPrimitiveLimit: Bool
    }

    /// Scans a page's ink once. Cheap relative to rendering, but not free, so callers share the result.
    func scanPageInk(on page: PDFPage) -> PageInkScan? {
        guard let pageRef = NativePDFPage.effectivePageRef(for: page) else { return nil }
        let scanner = PDFImageScanner()
        let images = scanner.scan(pageRef: pageRef)
        return PageInkScan(
            images: images,
            vectorPrimitives: scanner.rawVectorPrimitives,
            didReachVectorPrimitiveLimit: scanner.didReachVectorPrimitiveLimit
        )
    }

    /// Where a snip's pixels came from, which also decides how it should be offered on the pasteboard.
    enum SnipProvenance: Sendable {
        /// Cropped from one embedded image's own pixels.
        case authenticPixels
        /// Vectors and text only: the PDF slice is the truest representation, at any zoom.
        case vector
        /// Several overlapping objects, so the page region had to be rendered.
        case compositeRender
    }

    /// Resolves the best available source for a snip of `pdfRect` using **one** page scan: the figure's
    /// own embedded pixels when that provably loses nothing, otherwise an adaptive high-DPI render.
    func snipImage(
        for pdfRect: CGRect,
        on page: PDFPage,
        pageIndex: Int,
        baseData: Data?,
        cacheHandle: PDFContentStreamEditor.DocumentCacheHandle? = nil,
        viewportScale: CGFloat = 1.0
    ) -> (image: NSImage, provenance: SnipProvenance) {
        let inkScan = scanPageInk(on: page)

        if let authentic = authenticCrop(
            for: pdfRect,
            on: page,
            pageIndex: pageIndex,
            baseData: baseData,
            cacheHandle: cacheHandle,
            inkScan: inkScan
        ) {
            return (authentic, .authenticPixels)
        }

        let scale = optimalRenderScale(
            for: pdfRect,
            on: page,
            minimumScale: 3.0,
            viewportScale: viewportScale,
            scannedImages: inkScan?.images
        )
        let rendered = renderRetinaCrop(page: page, cropRect: pdfRect, scale: scale)

        // With no raster anywhere in the region, what is there is vectors and text, so the PDF
        // slice carries it exactly and should be preferred over any bitmap.
        let touchesRaster = (inkScan?.images ?? []).contains { $0.rect.intersects(pdfRect) }
        return (rendered, touchesRaster ? .compositeRender : .vector)
    }

    /// Decides whether `pdfRect` can be served from a single embedded image's own pixels with nothing lost.
    ///
    /// Deliberately conservative — it answers `nil` unless every one of these holds, because the cost of a
    /// wrong `yes` is silently dropping a lecturer's arrow or a label from the snip, while the cost of a
    /// wrong `no` is only a high-DPI render:
    ///
    /// 1. The region lies wholly inside one image's *visible* bounds, so no pixel is invented.
    /// 2. That image is upright (no rotation, skew or mirroring) and rectangularly clipped.
    /// 3. That image is fully opaque — no `/SMask`, no `/Matte`, `/ca == 1`, normal blend mode and no
    ///    ExtGState soft mask. Only then may anything painted *behind* it be disregarded, because none
    ///    of it can show through.
    /// 4. Nothing at all is painted *after* it inside the region: no later image, no later vector fill
    ///    or stroke. Anything on top would be lost.
    /// 5. No *visible* text touches the region. Invisible OCR text (`3 Tr` and the clip-only `7 Tr`) is
    ///    ignored, so scanned pages carrying an OCR layer still qualify for authentic pixels.
    func authenticCropSource(
        for pdfRect: CGRect,
        on page: PDFPage,
        pageIndex: Int,
        baseData: Data?,
        cacheHandle: PDFContentStreamEditor.DocumentCacheHandle? = nil,
        inkScan: PageInkScan? = nil
    ) -> AuthenticCropSource? {
        guard pdfRect.width > 0.5, pdfRect.height > 0.5 else { return nil }
        guard let scan = inkScan ?? scanPageInk(on: page) else { return nil }
        let images = scan.images

        // If the ink record was truncated, absence of ink can no longer be proven.
        guard !scan.didReachVectorPrimitiveLimit else { return nil }

        let tolerance: CGFloat = 0.5
        let candidates = images.filter { image in
            // A clip only disqualifies the image when its exact shape is unknown *and* it actually
            // cuts something: then the visible shape cannot be reproduced. An exactly captured clip
            // of any shape is fine, because it can be applied to the authentic pixels.
            let clipIsUsable = image.clipIsExact || !image.isVisiblyCropped
            return image.isFullyOpaque
                && clipIsUsable
                && image.rawWidth > 0 && image.rawHeight > 0
                && image.unclippedRect.width > 0.01 && image.unclippedRect.height > 0.01
                && image.rect.insetBy(dx: -tolerance, dy: -tolerance).contains(pdfRect)
        }
        guard let target = candidates.max(by: { $0.drawIndex < $1.drawIndex }) else { return nil }

        // Rule: nothing painted after the target may touch the region.
        for image in images where image.drawIndex > target.drawIndex {
            if image.rect.intersects(pdfRect) { return nil }
        }
        for primitive in scan.vectorPrimitives where primitive.drawIndex > target.drawIndex {
            if primitive.rect.intersects(pdfRect) { return nil }
        }

        // Rule: visible text anywhere in the region disqualifies it; invisible OCR text does not.
        if hasVisibleText(
            in: pdfRect, on: page, pageIndex: pageIndex, baseData: baseData, cacheHandle: cacheHandle
        ) {
            return nil
        }

        // The placement must be invertible to map a page region back onto the image's pixels.
        guard abs(target.ctm.a * target.ctm.d - target.ctm.b * target.ctm.c) > 1e-6 else { return nil }

        return AuthenticCropSource(
            imageName: target.name,
            formPath: target.formPath,
            placedRect: target.unclippedRect,
            visibleRect: target.rect,
            rawWidth: target.rawWidth,
            rawHeight: target.rawHeight,
            drawIndex: target.drawIndex,
            ctm: target.ctm,
            placement: target.pixelPlacement,
            clipPaths: target.clipPaths
        )
    }

    // MARK: - Telling the user which tier they got

    /// Which source an export came from, and the true pixel size behind it.
    ///
    /// Shown in the UI because the difference matters and is otherwise invisible: authentic pixels
    /// are the file's own and lose nothing, a vector re-render is exact at any size, and a
    /// composite is a picture of the page at a chosen density. Without this the user cannot tell
    /// which one they are looking at.
    struct SourceReport: Sendable, Equatable {
        enum Tier: Sendable, Equatable {
            case authentic
            case vector
            case composite
        }

        let tier: Tier
        let pixelWidth: Int
        let pixelHeight: Int

        /// A short phrase for a menu or a toast.
        var label: String {
            switch tier {
            case .authentic:
                return pixelWidth > 0 && pixelHeight > 0
                    ? "Authentic \(pixelWidth)×\(pixelHeight)"
                    : "Authentic"
            case .vector:
                return "Vector"
            case .composite:
                return pixelWidth > 0 && pixelHeight > 0
                    ? "Composite \(pixelWidth)×\(pixelHeight)"
                    : "Composite"
            }
        }
    }

    /// What a figure would be served from.
    func sourceReport(for hotspot: Hotspot, on page: PDFPage) -> SourceReport {
        let toDisplay = page.transform(for: .mediaBox)
        if hotspot.kind == .image, !hotspot.isVectorGraphic,
           let source = authenticFigureSource(for: hotspot, on: page) {
            // A crop reports what the crop will hold, not the whole sheet it came from.
            let region = Self.clipOnlyCrops(source.clipPaths) ? source.visibleRect : source.placedRect
            let displayRegion = region.applying(toDisplay).standardized
            let density = source.nativePixelsPerPoint
            let width = Int((displayRegion.width * density).rounded())
            let height = Int((displayRegion.height * density).rounded())
            return SourceReport(
                tier: .authentic,
                pixelWidth: max(1, width),
                pixelHeight: max(1, height)
            )
        }
        if hotspot.isVectorGraphic {
            return SourceReport(tier: .vector, pixelWidth: 0, pixelHeight: 0)
        }
        let rect = hotspot.pdfRect(in: page.bounds(for: .mediaBox))
        let displayRect = rect.applying(toDisplay).standardized
        let scale = optimalRenderScale(for: rect, on: page, minimumScale: 3.0)
        return SourceReport(
            tier: .composite,
            pixelWidth: max(1, Int((displayRect.width * scale).rounded())),
            pixelHeight: max(1, Int((displayRect.height * scale).rounded()))
        )
    }

    /// The same, for an arbitrary region — the `s` snip's question rather than a figure's.
    func sourceReport(for provenance: SnipProvenance, image: NSImage) -> SourceReport {
        let cg = image.resolvedCGImage()
        let width = cg?.width ?? 0
        let height = cg?.height ?? 0
        switch provenance {
        case .authenticPixels:
            return SourceReport(tier: .authentic, pixelWidth: width, pixelHeight: height)
        case .vector:
            return SourceReport(tier: .vector, pixelWidth: width, pixelHeight: height)
        case .compositeRender:
            return SourceReport(tier: .composite, pixelWidth: width, pixelHeight: height)
        }
    }

    /// Resolves the authentic source for a *figure*, rather than for a snip of a region.
    ///
    /// The two ask for different things, so they are gated differently. A snip promises what the
    /// page shows, so it has to prove nothing is painted over the region and no visible text sits
    /// in it. "Copy Authentic Image" promises the opposite — the figure's own layer, whatever was
    /// drawn on top of it afterwards — so those rules would be wrong here. All that must hold is
    /// that the image can be identified and its placement inverted.
    func authenticFigureSource(
        for hotspot: Hotspot,
        on page: PDFPage,
        inkScan: PageInkScan? = nil
    ) -> AuthenticCropSource? {
        guard hotspot.kind == .image, !hotspot.isVectorGraphic else { return nil }
        // Several slices are stitched from their own streams instead; that path already keeps every
        // pixel and must not be disturbed.
        guard (hotspot.sliceNames?.count ?? 0) <= 1 else { return nil }
        guard let scan = inkScan ?? scanPageInk(on: page) else { return nil }

        let intrinsicRect = hotspot.pdfRect(in: page.bounds(for: .mediaBox))
        guard let target = Self.matchExtractedImage(
            for: hotspot, intrinsicRect: intrinsicRect, in: scan.images
        ) else { return nil }

        guard target.rawWidth > 0, target.rawHeight > 0,
              target.unclippedRect.width > 0.01, target.unclippedRect.height > 0.01 else { return nil }
        // The placement must be invertible to map a page region back onto the image's pixels.
        guard abs(target.ctm.a * target.ctm.d - target.ctm.b * target.ctm.c) > 1e-6 else { return nil }

        return AuthenticCropSource(
            imageName: target.name,
            formPath: target.formPath,
            placedRect: target.unclippedRect,
            visibleRect: target.rect,
            rawWidth: target.rawWidth,
            rawHeight: target.rawHeight,
            drawIndex: target.drawIndex,
            ctm: target.ctm,
            placement: target.pixelPlacement,
            clipPaths: target.clipPaths
        )
    }

    /// Whether a clip merely *crops* the image rather than *shaping* it.
    ///
    /// The distinction decides what "Copy Authentic Image" even means. A rectangular clip says the
    /// figure **is** the visible rectangle: PowerPoint crops a single image this way constantly,
    /// and the hidden part routinely belongs to a different figure altogether, so handing it over
    /// would be giving the user someone else's content. A clip of any other shape is a mask over
    /// this figure's own pixels — page 94's scalpel photo under its diagonal — and there the
    /// figure really is the whole image, so the clip is ignored and the layer is copied.
    ///
    /// Tested by asking whether the path covers the four corners of its own bounding box, which a
    /// rectangle does and a triangle, round-rect or star does not. Vertex count cannot answer
    /// this: a triangle has fewer vertices than a rectangle.
    static func clipOnlyCrops(_ paths: [PDFImageScanner.ClipPath]) -> Bool {
        guard !paths.isEmpty else { return true }
        for clip in paths {
            let box = clip.path.boundingBox
            guard box.width > 0.01, box.height > 0.01,
                  box.minX.isFinite, box.minY.isFinite,
                  box.maxX.isFinite, box.maxY.isFinite else { return false }
            let inset = min(0.25, min(box.width, box.height) / 8.0)
            let rule: CGPathFillRule = clip.isEvenOdd ? .evenOdd : .winding
            let corners = [
                CGPoint(x: box.minX + inset, y: box.minY + inset),
                CGPoint(x: box.maxX - inset, y: box.minY + inset),
                CGPoint(x: box.minX + inset, y: box.maxY - inset),
                CGPoint(x: box.maxX - inset, y: box.maxY - inset)
            ]
            for corner in corners where !clip.path.contains(corner, using: rule) {
                return false
            }
        }
        return true
    }

    /// True when text that actually paints ink touches `rect`. Text drawn in rendering mode 3 (invisible)
    /// or 7 (add-to-clip only) paints nothing, so an OCR layer never counts as ink.
    private func hasVisibleText(
        in rect: CGRect,
        on page: PDFPage,
        pageIndex: Int,
        baseData: Data?,
        cacheHandle: PDFContentStreamEditor.DocumentCacheHandle?
    ) -> Bool {
        guard let selection = page.selection(for: rect),
              let text = selection.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        // Without the page's bytes the rendering mode cannot be read, so the text must be assumed visible.
        guard let baseData else { return true }

        let byLine = selection.selectionsByLine()
        let lineSelections = byLine.isEmpty ? [selection] : byLine
        for lineSelection in lineSelections {
            let bounds = lineSelection.bounds(for: page)
            guard !bounds.isNull, bounds.intersects(rect) else { continue }
            guard let inspected = PDFContentStreamEditor.inspectTextLineRuns(
                onPage: pageIndex,
                intersectingRect: bounds,
                inBaseData: baseData,
                cacheHandle: cacheHandle
            ), !inspected.runs.isEmpty else {
                // The line could not be read back, so it cannot be proven invisible.
                return true
            }
            let paintsInk = inspected.runs.contains { run in
                run.renderingMode != 3 && run.renderingMode != 7 && run.pageRect.intersects(rect)
            }
            if paintsInk { return true }
        }
        return false
    }

    /// True when `rect` intersects at least one scanned raster image and contains zero vector primitives
    /// and zero visible text — i.e., enlarging it cannot re-evaluate vector paths and must resample pixels.
    func isPureRasterRegion(
        _ rect: CGRect,
        on page: PDFPage,
        pageIndex: Int,
        baseData: Data? = nil,
        cacheHandle: PDFContentStreamEditor.DocumentCacheHandle? = nil,
        inkScan: PageInkScan? = nil
    ) -> Bool {
        guard let scan = inkScan ?? scanPageInk(on: page),
              !scan.didReachVectorPrimitiveLimit else { return false }
        guard scan.images.contains(where: { $0.rect.intersects(rect) }) else { return false }
        if scan.vectorPrimitives.contains(where: { $0.rect.intersects(rect) }) { return false }
        if hasVisibleText(
            in: rect,
            on: page,
            pageIndex: pageIndex,
            baseData: baseData,
            cacheHandle: cacheHandle
        ) {
            return false
        }
        return true
    }

    /// Crops `pdfRect` straight out of an embedded image's own decoded pixels when
    /// `authenticCropSource` proves that is safe, and `nil` otherwise so the caller renders instead.
    /// The result's point size is `pdfRect`, so it carries its true native density.
    ///
    /// The two flags separate the two things a caller can want. A snip is WYSIWYG, so it keeps the
    /// defaults: the clip is honoured and a stretched placement is matched. "Copy Authentic Image"
    /// wants the layer itself, so it passes `respectClip: false, matchPlacedAspect: false` and gets
    /// unclipped, unstretched native pixels.
    func authenticCrop(
        for pdfRect: CGRect,
        on page: PDFPage,
        pageIndex: Int,
        baseData: Data?,
        cacheHandle: PDFContentStreamEditor.DocumentCacheHandle? = nil,
        inkScan: PageInkScan? = nil,
        respectClip: Bool = true,
        matchPlacedAspect: Bool = true
    ) -> NSImage? {
        guard let source = authenticCropSource(
            for: pdfRect,
            on: page,
            pageIndex: pageIndex,
            baseData: baseData,
            cacheHandle: cacheHandle,
            inkScan: inkScan
        ) else { return nil }
        return authenticCrop(
            from: source,
            region: pdfRect,
            on: page,
            respectClip: respectClip,
            matchPlacedAspect: matchPlacedAspect
        )
    }

    /// Extracts `region` from an already-resolved authentic source.
    ///
    /// Split out so a caller that resolved the source for its own reasons can ask for a different
    /// region of the same image. "Copy Authentic Image" needs exactly that: it resolves the
    /// *figure* rather than a snip region, and then wants the figure's whole placed rect, which
    /// re-resolving would reject because the figure's visible rect is smaller than its placement
    /// whenever a clip is cutting it.
    func authenticCrop(
        from source: AuthenticCropSource,
        region pdfRect: CGRect,
        on page: PDFPage,
        respectClip: Bool = true,
        matchPlacedAspect: Bool = true
    ) -> NSImage? {
        guard pdfRect.width > 0.01, pdfRect.height > 0.01 else { return nil }
        guard let pageRef = NativePDFPage.effectivePageRef(for: page),
              let full = PDFImageScanner.extractNativeImage(
                from: pageRef, imageName: source.imageName, formPath: source.formPath
              ),
              let fullCG = full.resolvedCGImage() else { return nil }

        let pixelW = CGFloat(fullCG.width)
        let pixelH = CGFloat(fullCG.height)
        guard pixelW > 0, pixelH > 0 else { return nil }

        var result: CGImage

        // A figure is seen through the page's own `/Rotate` as well as its placement matrix.
        // PowerPoint exports draw photos with a quarter-turn matrix on a page rotated back by
        // `/Rotate 90`; applying only the matrix's turn handed back every such photo lying on its
        // side. Working in display space — the space the page is actually seen in — gives the
        // orientation the reader sees. On an upright page the transform is a translation only.
        let toDisplay = page.transform(for: .mediaBox)
        let displayCTM = source.ctm.concatenating(toDisplay)
        let displayRegion = pdfRect.applying(toDisplay).standardized

        switch PDFImageScanner.PixelPlacement.of(displayCTM) {
        case .axisAligned(let quarterTurns, let mirrored):
            // Map the page region back through the placement into the image's unit square, then onto
            // its pixel grid. An axis-aligned placement keeps the region a rectangle, so this is an
            // exact integer crop: no resampling.
            let unit = displayRegion.applying(displayCTM.inverted())
            // Inverting the placement introduces tiny floating-point error, so an edge that is
            // really on a pixel boundary can read as 480.0000001. Snapping first keeps an exactly
            // aligned region exact instead of widening it by a pixel.
            func snapped(_ value: CGFloat) -> CGFloat {
                abs(value - value.rounded()) < 1e-6 ? value.rounded() : value
            }
            let x0 = snapped(unit.minX * pixelW)
            let x1 = snapped(unit.maxX * pixelW)
            // Unit v runs up while pixel rows run down, so the top row comes from the larger v.
            let y0 = snapped((1 - unit.maxY) * pixelH)
            let y1 = snapped((1 - unit.minY) * pixelH)

            // Round outward so a partially covered edge pixel is kept rather than shaved off.
            let left = min(x0, x1).rounded(.down)
            let right = max(x0, x1).rounded(.up)
            let top = min(y0, y1).rounded(.down)
            let bottom = max(y0, y1).rounded(.up)
            let cropRect = CGRect(
                x: left,
                y: top,
                width: max(1, right - left),
                height: max(1, bottom - top)
            ).intersection(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1,
                  let cropped = fullCG.cropping(to: cropRect) else { return nil }

            // A quarter turn or a mirror is a pure permutation of those pixels.
            guard let oriented = Self.permutedImage(
                cropped, quarterTurns: quarterTurns, mirrored: mirrored
            ) else { return nil }
            result = oriented

            // WYSIWYG: a non-uniform placement means the figure is drawn to a different shape than
            // its own pixels, so match the shape it occupies — one resample, from authentic pixels.
            if matchPlacedAspect, source.isStretched {
                let density = source.nativePixelsPerPoint
                let targetW = max(1, Int((displayRegion.width * density).rounded()))
                let targetH = max(1, Int((displayRegion.height * density).rounded()))
                if targetW != result.width || targetH != result.height,
                   let resampled = Self.resampledImage(result, width: targetW, height: targetH) {
                    result = resampled
                }
            }

        case .arbitrary:
            // Rotated by something other than a quarter turn, or skewed. There is no permutation that
            // produces this, so do exactly one high-quality resample straight from the authentic
            // pixels — still never a picture of the page.
            let density = max(source.nativePixelsPerPoint, 1.0)
            guard let drawn = Self.rasterizedPlacement(
                of: fullCG, ctm: displayCTM, region: displayRegion, density: density
            ) else { return nil }
            result = drawn
        }

        // Honour a non-rectangular clip so the snip shows exactly what the page shows, instead of
        // revealing content the clip hides. Skipped entirely when the clip cannot cut this region,
        // which keeps the common case pixel-exact.
        if respectClip, !source.clipPaths.isEmpty,
           !Self.clipCertainlyContains(pdfRect, paths: source.clipPaths) {
            // The pixels are now in display space, so the clip has to be too.
            let displayClips = source.clipPaths.map { clip -> PDFImageScanner.ClipPath in
                var transform = toDisplay
                let turned = clip.path.copy(using: &transform) ?? clip.path
                return PDFImageScanner.ClipPath(path: turned, isEvenOdd: clip.isEvenOdd)
            }
            guard let clipped = Self.clippedImage(
                result, region: displayRegion, paths: displayClips
            ) else { return nil }
            result = clipped
        }

        return Self.pixelExactImage(result, size: displayRegion.size)
    }

    /// Wraps pixels so they come back out exactly as they went in.
    ///
    /// `NSImage(cgImage:size:)` sized in page points does not: asked for a CGImage later, it renders
    /// itself at the screen's scale whenever the pixels are sparser than that, so a 220x293 photo
    /// shown at 192x232 pt was copied and exported as 385x464 interpolated pixels — and reported as
    /// authentic. A bitmap representation hands back the very CGImage it was given.
    static func pixelExactImage(_ cgImage: CGImage, size: NSSize) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    /// Creates a bitmap context compatible with CoreGraphics' supported pixel formats:
    /// preserves 1-channel monochrome (`CGImageAlphaInfo.none`) when alpha is not needed and the source
    /// is opaque grayscale, and otherwise normalizes non-RGB spaces (Indexed, CMYK, Gray+alpha) to sRGB RGBA8.
    private static func makeTransformContext(
        for image: CGImage,
        width: Int,
        height: Int,
        requiresAlpha: Bool
    ) -> CGContext? {
        let hasSourceAlpha: Bool = {
            switch image.alphaInfo {
            case .none, .noneSkipLast, .noneSkipFirst: return false
            default: return true
            }
        }()
        if !requiresAlpha && !hasSourceAlpha,
           let cs = image.colorSpace,
           cs.model == .monochrome {
            let bpc = (image.bitsPerComponent == 16) ? 16 : 8
            let info: UInt32 = (bpc == 16)
                ? (CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
                : CGImageAlphaInfo.none.rawValue
            if let grayCtx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: bpc,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: info
            ) {
                return grayCtx
            }
        }
        let rgbSpace: CGColorSpace = {
            if let cs = image.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: rgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    /// Rotates by `quarterTurns` counter-clockwise and optionally mirrors horizontally. Interpolation
    /// is switched off: at exact quarter turns every source pixel lands on exactly one destination
    /// pixel, so this is a permutation of the pixels and loses nothing.
    private static func permutedImage(_ image: CGImage, quarterTurns: Int, mirrored: Bool) -> CGImage? {
        let turns = ((quarterTurns % 4) + 4) % 4
        if turns == 0 && !mirrored { return image }

        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        let swaps = (turns % 2 == 1)
        let destW = Int(swaps ? srcH : srcW)
        let destH = Int(swaps ? srcW : srcH)

        guard let ctx = makeTransformContext(for: image, width: destW, height: destH, requiresAlpha: false) else {
            return nil
        }
        ctx.interpolationQuality = .none

        ctx.translateBy(x: CGFloat(destW) / 2, y: CGFloat(destH) / 2)
        if mirrored { ctx.scaleBy(x: -1, y: 1) }
        ctx.rotate(by: CGFloat(turns) * .pi / 2)
        ctx.translateBy(x: -srcW / 2, y: -srcH / 2)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        return ctx.makeImage()
    }

    /// One high-quality resample to an exact pixel size.
    private static func resampledImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, width * height <= 64_000_000 else { return nil }
        guard let ctx = makeTransformContext(for: image, width: width, height: height, requiresAlpha: false) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Draws the whole image through its own placement matrix and keeps only `region`, for placements
    /// that are not a quarter turn. The source is the embedded pixels, so this stays authentic.
    private static func rasterizedPlacement(
        of image: CGImage,
        ctm: CGAffineTransform,
        region: CGRect,
        density: CGFloat
    ) -> CGImage? {
        // Manufacturing pixels, so the render budget applies.
        let budget = RenderBudget.current
        let clampedDensity = min(
            density,
            max(1.0, min(
                budget.maxPixelEdge / max(region.width, region.height),
                (budget.maxTotalPixels / max(1, region.width * region.height)).squareRoot()
            ))
        )
        let destW = max(1, Int((region.width * clampedDensity).rounded()))
        let destH = max(1, Int((region.height * clampedDensity).rounded()))
        guard destW * destH <= 64_000_000 else { return nil }

        guard let ctx = makeTransformContext(for: image, width: destW, height: destH, requiresAlpha: true) else {
            return nil
        }
        ctx.interpolationQuality = .high

        // Page space -> destination pixels, then the image's own unit-square placement.
        ctx.scaleBy(x: CGFloat(destW) / region.width, y: CGFloat(destH) / region.height)
        ctx.translateBy(x: -region.minX, y: -region.minY)
        ctx.concatenate(ctm)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return ctx.makeImage()
    }

    /// True when every clip path plainly contains `rect`, so clipping it would change nothing.
    /// Deliberately cautious: when unsure it answers `false`, and the clip is applied.
    private static func clipCertainlyContains(_ rect: CGRect, paths: [PDFImageScanner.ClipPath]) -> Bool {
        // Probe points cannot prove that a clip has no holes. A single rectangle can.
        paths.allSatisfy { clip in
            var bounds = CGRect.zero
            return clip.path.isRect(&bounds) && bounds.contains(rect)
        }
    }

    /// The copy payload deliberately contains the whole picture beneath a shaped
    /// clip. The temporary drag sprite must show only its visible pixels. Reuse
    /// the decoded bitmap and bound the extra allocation to this interaction.
    func clippedDragPreview(_ image: CGImage, for spot: Hotspot, on page: PDFPage) -> CGImage? {
        guard spot.imageHitPaths != nil,
              let source = authenticFigureSource(for: spot, on: page),
              source.clipPaths.contains(where: { !$0.path.isRect(nil) }) else { return nil }
        let transform = page.transform(for: .mediaBox)
        let visible = source.visibleRect.applying(transform).standardized
        let imageRect = (Self.clipOnlyCrops(source.clipPaths) ? source.visibleRect : source.placedRect)
            .applying(transform).standardized
        guard visible.width > 0, visible.height > 0, imageRect.width > 0, imageRect.height > 0 else { return nil }
        let scale = min(1.0, 2048 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * scale * min(1, visible.width / imageRect.width)).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale * min(1, visible.height / imageRect.height)).rounded()))
        guard let context = Self.makeTransformContext(for: image, width: width, height: height, requiresAlpha: true) else {
            return nil
        }
        context.scaleBy(x: CGFloat(width) / visible.width, y: CGFloat(height) / visible.height)
        context.translateBy(x: -visible.minX, y: -visible.minY)
        for clip in source.clipPaths {
            var matrix = transform
            guard let displayPath = clip.path.copy(using: &matrix) else { return nil }
            context.addPath(displayPath)
            context.clip(using: clip.isEvenOdd ? .evenOdd : .winding)
        }
        context.draw(image, in: imageRect)
        return context.makeImage()
    }

    /// Applies the page's clip paths to an image that covers `region`, leaving the hidden parts
    /// transparent rather than exposing content the page never showed.
    private static func clippedImage(
        _ image: CGImage,
        region: CGRect,
        paths: [PDFImageScanner.ClipPath]
    ) -> CGImage? {
        let destW = image.width
        let destH = image.height
        guard destW > 0, destH > 0, region.width > 0.01, region.height > 0.01 else { return nil }

        guard let ctx = makeTransformContext(for: image, width: destW, height: destH, requiresAlpha: true) else {
            return nil
        }
        ctx.interpolationQuality = .high

        // Work in page space so the clip paths apply unchanged; the mapping is a pure scale and
        // translate onto the image's own pixel grid, so the visible pixels stay aligned.
        ctx.scaleBy(x: CGFloat(destW) / region.width, y: CGFloat(destH) / region.height)
        ctx.translateBy(x: -region.minX, y: -region.minY)
        for clip in paths {
            ctx.addPath(clip.path)
            if clip.isEvenOdd {
                ctx.clip(using: .evenOdd)
            } else {
                ctx.clip()
            }
        }
        ctx.draw(image, in: region)
        return ctx.makeImage()
    }

    /// Pre-decodes a lazy/compressed `CGImage` backing into an eager `sRGB` bitmap `CGImage` off the main thread
    /// so assigning `CGImage` to `CALayer.contents` on `mouseDown` incurs zero synchronous JPEG decode cost.
    public nonisolated static func predecodedCGImage(from image: NSImage) -> CGImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0 && h > 0 && (w * h) <= 24_000_000 else { return cg }
        // Only rasterize compressed image-source CGImages (already-rendered CGContext bitmaps have utType == nil).
        if cg.utType == nil { return cg }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return cg }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    /// Stitches sliced image strips directly from their native XObject streams into a unified high-resolution image,
    /// guaranteeing 100% native pixel fidelity with zero page screenshot fallback and zero foreground obstruction.
    public static func stitchNativeSlices(sliceNames: [String], sliceRects: [CGRect]? = nil, on pageRef: CGPDFPage) -> NSImage? {
        // A partial stitch would suppress the caller's whole-region fallback.
        if let sliceRects, sliceRects.count != sliceNames.count { return nil }
        let scanner = PDFImageScanner()
        var availableImgs = scanner.scan(pageRef: pageRef)
        var sliceEntries: [(name: String, rect: CGRect, image: CGImage)] = []
        var imageCache: [String: CGImage] = [:]

        for (idx, name) in sliceNames.enumerated() {
            let expectedRect = sliceRects?[idx]
            let matchedIdx: Int?
            if let expected = expectedRect {
                matchedIdx = availableImgs.enumerated()
                    .filter { $0.element.name == name && $0.element.formPath.isEmpty }
                    .min(by: {
                        let d0 = hypot($0.element.rect.midX - expected.midX, $0.element.rect.midY - expected.midY)
                        let d1 = hypot($1.element.rect.midX - expected.midX, $1.element.rect.midY - expected.midY)
                        return d0 < d1
                    })?.offset
            } else {
                matchedIdx = availableImgs.firstIndex(where: { $0.name == name })
            }
            guard let matchIdx = matchedIdx else { return nil }
            let matched = availableImgs.remove(at: matchIdx)
            if let expected = expectedRect {
                guard abs(expected.minX - matched.rect.minX) <= 0.25,
                      abs(expected.minY - matched.rect.minY) <= 0.25,
                      abs(expected.maxX - matched.rect.maxX) <= 0.25,
                      abs(expected.maxY - matched.rect.maxY) <= 0.25 else { return nil }
            }
            // Complex non-rectangular masks, rotated/mirrored CTMs, or visibly clipped strips require adaptive Retina rendering
            if matched.clipVertexCount > 4 || !matched.isAxisAlignedUpright || matched.isVisiblyCropped {
                return nil
            }
            let cacheKey = matched.formPath.isEmpty ? name : "\(matched.formPath.joined(separator: "/"))/\(name)"
            let cg: CGImage
            if let cached = imageCache[cacheKey] {
                cg = cached
            } else {
                guard let nsImg = PDFImageScanner.extractNativeImage(from: pageRef, imageName: name, formPath: matched.formPath.isEmpty ? nil : matched.formPath),
                      let extractedCG = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                imageCache[cacheKey] = extractedCG
                cg = extractedCG
            }
            sliceEntries.append((name: name, rect: expectedRect ?? matched.rect, image: cg))
        }

        guard sliceEntries.count >= 2 else {
            return sliceEntries.first.map { NSImage(cgImage: $0.image, size: NSSize(width: $0.image.width, height: $0.image.height)) }
        }

        // Compute total bounding box in PDF space (bottom-left origin)
        var totalPdfRect = sliceEntries[0].rect
        for s in sliceEntries.dropFirst() {
            totalPdfRect = totalPdfRect.union(s.rect)
        }
        guard totalPdfRect.width > 0 && totalPdfRect.height > 0 else { return nil }

        // Determine target pixel dimensions proportionally using maximum native XObject pixel density
        // (avoids 50% downscaling on 2D grids and seam stretch when strips overlap slightly)
        // A magnified band may have fewer than one pixel per point.
        // Start from its real density. Keep the legacy grid budget unchanged.
        let minimumDensity: CGFloat = sliceEntries.count <= 3 ? 0 : 1
        var maxPxPerPtX = minimumDensity
        var maxPxPerPtY = minimumDensity
        for s in sliceEntries {
            maxPxPerPtX = max(maxPxPerPtX, CGFloat(s.image.width) / max(1.0, s.rect.width))
            maxPxPerPtY = max(maxPxPerPtY, CGFloat(s.image.height) / max(1.0, s.rect.height))
        }
        let maxDim: CGFloat = 6000.0
        let rawW = totalPdfRect.width * maxPxPerPtX
        let rawH = totalPdfRect.height * maxPxPerPtY
        let clampScale = min(1.0, min(maxDim / max(1.0, rawW), maxDim / max(1.0, rawH)))

        let isVerticalStack = sliceEntries.allSatisfy { abs($0.rect.width - sliceEntries[0].rect.width) <= 4.0 && abs($0.rect.origin.x - sliceEntries[0].rect.origin.x) <= 4.0 }
        let isHorizontalStrip = sliceEntries.allSatisfy { abs($0.rect.height - sliceEntries[0].rect.height) <= 4.0 && abs($0.rect.origin.y - sliceEntries[0].rect.origin.y) <= 4.0 }

        let targetPixelW: Int
        let targetPixelH: Int
        if isVerticalStack && clampScale == 1.0 {
            targetPixelW = max(2, sliceEntries.map(\.image.width).max() ?? Int(rawW.rounded()))
            targetPixelH = max(2, Int((totalPdfRect.height * maxPxPerPtY).rounded()))
        } else if isHorizontalStrip && clampScale == 1.0 {
            targetPixelW = max(2, Int((totalPdfRect.width * maxPxPerPtX).rounded()))
            targetPixelH = max(2, sliceEntries.map(\.image.height).max() ?? Int(rawH.rounded()))
        } else {
            targetPixelW = max(2, Int((rawW * clampScale).rounded()))
            targetPixelH = max(2, Int((rawH * clampScale).rounded()))
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetPixelW,
            height: targetPixelH,
            bitsPerComponent: 8,
            bytesPerRow: targetPixelW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high

        // In PDF coordinates (bottom-left origin) and CGContext (bottom-left origin):
        for s in sliceEntries {
            let destX = (s.rect.origin.x - totalPdfRect.origin.x) / totalPdfRect.width * CGFloat(targetPixelW)
            let destY = (s.rect.origin.y - totalPdfRect.origin.y) / totalPdfRect.height * CGFloat(targetPixelH)
            let destW = s.rect.width / totalPdfRect.width * CGFloat(targetPixelW)
            let destH = s.rect.height / totalPdfRect.height * CGFloat(targetPixelH)
            ctx.draw(s.image, in: CGRect(x: destX, y: destY, width: destW, height: destH))
        }

        guard let finalCG = ctx.makeImage() else { return nil }
        return NSImage(cgImage: finalCG, size: NSSize(width: targetPixelW, height: targetPixelH))
    }

    private func pixelDimensions(of image: NSImage) -> CGSize {
        // Take the largest representation, matching `resolvedCGImage`, so a proxy rep never
        // understates the real resolution.
        let bitmapReps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        if let rep = bitmapReps.max(by: { ($0.pixelsWide * $0.pixelsHigh) < ($1.pixelsWide * $1.pixelsHigh) }) {
            return CGSize(width: CGFloat(rep.pixelsWide), height: CGFloat(rep.pixelsHigh))
        }
        // Otherwise ask the image itself rather than assuming a scale factor.
        if let cg = image.resolvedCGImage(), cg.width > 0, cg.height > 0 {
            return CGSize(width: CGFloat(cg.width), height: CGFloat(cg.height))
        }
        return CGSize(width: max(2, image.size.width), height: max(2, image.size.height))
    }

    /// The opaque page white used for snips and composites: a page really is white, and filling it
    /// stops dark-mode inversion from turning black line art invisible.
    public static var opaquePageWhite: CGColor { CGColor(red: 1, green: 1, blue: 1, alpha: 1) }

    /// The ceiling on **rendered** output, which exists only to bound memory.
    ///
    /// A direct copy of a figure's embedded pixels is never subject to it: when the authentic
    /// source can be handed back as-is, the file's own resolution is the answer, however large.
    /// The budget applies where pixels have to be manufactured — a page render, or a resample of
    /// authentic pixels forced by an off-axis placement.
    public struct RenderBudget: Sendable {
        public var maxPixelEdge: CGFloat
        public var maxTotalPixels: CGFloat

        public init(maxPixelEdge: CGFloat, maxTotalPixels: CGFloat) {
            self.maxPixelEdge = maxPixelEdge
            self.maxTotalPixels = maxTotalPixels
        }

        public static let standard = RenderBudget(maxPixelEdge: 8192, maxTotalPixels: 64_000_000)

        static let pixelEdgeKey = "ExtractInteract.MaxRenderPixelEdge"
        static let totalPixelsKey = "ExtractInteract.MaxRenderTotalPixels"

        /// Reads the user's preference, falling back to `HardwareProfile.current.defaultRenderBudget`.
        /// Values are sanity-clamped so a stray setting cannot ask for a render too small to be useful
        /// or large enough to thrash.
        public static var current: RenderBudget {
            let defaults = UserDefaults.standard
            var budget = HardwareProfile.current.defaultRenderBudget
            let edge = defaults.double(forKey: pixelEdgeKey)
            if edge > 0 {
                budget.maxPixelEdge = CGFloat(min(max(edge, 512), 32_768))
            }
            let total = defaults.double(forKey: totalPixelsKey)
            if total > 0 {
                budget.maxTotalPixels = CGFloat(min(max(total, 250_000), 512_000_000))
            }
            return budget
        }
    }

    /// Creates a bitmap context tagged **sRGB**, so rendered output reproduces exactly in colour-managed
    /// apps instead of carrying an unmanaged device space. This matches the extraction path, which has
    /// always worked in sRGB, so the two no longer disagree about what a colour means.
    /// A `backgroundFill` of `nil` leaves the context fully transparent.
    private static func makeSRGBRenderContext(
        pixelWidth: Int,
        pixelHeight: Int,
        backgroundFill: CGColor?
    ) -> (context: CGContext, graphics: NSGraphicsContext)? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)

        if let backgroundFill {
            context.setFillColor(backgroundFill)
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        }

        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        graphics.imageInterpolation = .high
        return (context, graphics)
    }

    /// Wraps a finished render as an `NSImage` whose point size is `pointSize` while its representation
    /// keeps the full pixel count, so the true density survives encoding and TIFF round-trips.
    private static func makeRenderedImage(from context: CGContext, pointSize: CGSize) -> NSImage? {
        guard let cgImage = context.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = pointSize
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        return image
    }

    /// `pointScale` is the composite's true pixels-per-point, so its logical size reflects the
    /// density it was actually rendered at rather than a baked-in assumption.
    private func renderCompositeBitmap(
        pixelWidth: Int,
        pixelHeight: Int,
        pointScale: CGFloat,
        backgroundFill: CGColor? = NativePDFExtractor.opaquePageWhite,
        draw: (CGContext, Int, Int) -> Void
    ) -> NSImage? {
        let w = max(2, pixelWidth)
        let h = max(2, pixelHeight)
        guard let (ctx, graphicsCtx) = Self.makeSRGBRenderContext(
            pixelWidth: w, pixelHeight: h, backgroundFill: backgroundFill
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsCtx
        draw(ctx, w, h)
        NSGraphicsContext.restoreGraphicsState()

        let scale = max(0.01, pointScale)
        let compositePointSize = NSSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        return Self.makeRenderedImage(from: ctx, pointSize: compositePointSize)
    }

    /// Pixels per point of the densest input, so a composite is rendered at the best quality any of
    /// its parts can offer instead of a fixed guess that throws away a high-resolution figure.
    private func compositeDensity(of images: [NSImage], dims: [CGSize]) -> CGFloat {
        var density: CGFloat = 1
        for (image, dim) in zip(images, dims) {
            let pointW = max(1, image.size.width)
            let pointH = max(1, image.size.height)
            density = max(density, max(dim.width / pointW, dim.height / pointH))
        }
        return max(1, density)
    }

    /// Lowers `density` only as far as the render budget requires for a composite of this point size.
    private func densityWithinBudget(
        _ density: CGFloat,
        pointWidth: CGFloat,
        pointHeight: CGFloat
    ) -> CGFloat {
        let budget = RenderBudget.current
        let w = max(1, pointWidth)
        let h = max(1, pointHeight)
        let ceiling = max(1, min(
            budget.maxPixelEdge / max(w, h),
            (budget.maxTotalPixels / (w * h)).squareRoot()
        ))
        return max(1, min(density, ceiling))
    }

    /// Stitches multiple images horizontally side-by-side with an elegant spacing gutter and solid white backing.
    /// Perfect for Notion comparison tables, study flashcards, pathology case notes, and histology comparisons.
    /// Logical point size is set to 1/3 of pixel backing so it pastes at natural column width in Notion and Notes.
    public func stitchImagesHorizontally(_ images: [NSImage], spacing: CGFloat = 16.0) -> NSImage? {
        guard !images.isEmpty else { return nil }
        if images.count == 1 { return images[0] }

        // Lay the row out in points, then render it at the densest input's own resolution so a
        // high-resolution figure keeps every pixel it has.
        let dims = images.map { pixelDimensions(of: $0) }
        let pointH = max(1, images.map { max(1, $0.size.height) }.max() ?? 1)
        let pointWidths = images.map { pointH * (max(1, $0.size.width) / max(1, $0.size.height)) }
        let totalPointW = pointWidths.reduce(0, +) + CGFloat(images.count - 1) * spacing

        let density = densityWithinBudget(
            compositeDensity(of: images, dims: dims), pointWidth: totalPointW, pointHeight: pointH
        )
        let pixelSpacing = spacing * density
        let targetPixelH = pointH * density
        let scaledPixelWidths = pointWidths.map { $0 * density }
        let totalPixelW = scaledPixelWidths.reduce(0, +) + CGFloat(images.count - 1) * pixelSpacing

        return renderCompositeBitmap(
            pixelWidth: Int(totalPixelW.rounded()),
            pixelHeight: Int(targetPixelH.rounded()),
            pointScale: density
        ) { _, _, _ in
            var currentX: CGFloat = 0
            for (index, img) in images.enumerated() {
                let itemW = scaledPixelWidths[index]
                let destRect = NSRect(x: currentX, y: 0, width: itemW, height: targetPixelH)
                img.draw(in: destRect, from: NSRect(origin: .zero, size: img.size), operation: .sourceOver, fraction: 1.0)
                currentX += itemW + pixelSpacing
            }
        }
    }

    /// Stitches multiple images vertically stacked with unified column width and solid white backing.
    public func stitchImagesVertically(_ images: [NSImage], spacing: CGFloat = 16.0) -> NSImage? {
        guard !images.isEmpty else { return nil }
        if images.count == 1 { return images[0] }

        let dims = images.map { pixelDimensions(of: $0) }
        let pointW = max(1, images.map { max(1, $0.size.width) }.max() ?? 1)
        let pointHeights = images.map { pointW * (max(1, $0.size.height) / max(1, $0.size.width)) }
        let totalPointH = pointHeights.reduce(0, +) + CGFloat(images.count - 1) * spacing

        let density = densityWithinBudget(
            compositeDensity(of: images, dims: dims), pointWidth: pointW, pointHeight: totalPointH
        )
        let pixelSpacing = spacing * density
        let targetPixelW = pointW * density
        let scaledPixelHeights = pointHeights.map { $0 * density }
        let totalPixelH = scaledPixelHeights.reduce(0, +) + CGFloat(images.count - 1) * pixelSpacing

        return renderCompositeBitmap(
            pixelWidth: Int(targetPixelW.rounded()),
            pixelHeight: Int(totalPixelH.rounded()),
            pointScale: density
        ) { _, _, h in
            // In NSGraphicsContext (flipped = false), draw top-to-bottom starting from y = totalPixelH - itemH
            var currentTop = CGFloat(h)
            for (index, img) in images.enumerated() {
                let itemH = scaledPixelHeights[index]
                currentTop -= itemH
                let destRect = NSRect(x: 0, y: currentTop, width: targetPixelW, height: itemH)
                img.draw(in: destRect, from: NSRect(origin: .zero, size: img.size), operation: .sourceOver, fraction: 1.0)
                currentTop -= pixelSpacing
            }
        }
    }

    /// Stitches multiple images into a balanced grid (2 columns by default) with solid white backing.
    public func stitchImagesGrid(_ images: [NSImage], columns: Int = 2, spacing: CGFloat = 16.0) -> NSImage? {
        guard !images.isEmpty else { return nil }
        if images.count == 1 { return images[0] }
        let cols = max(1, min(columns, images.count))
        let rows = (images.count + cols - 1) / cols
        if rows == 1 { return stitchImagesHorizontally(images, spacing: spacing) }

        let dims = images.map { pixelDimensions(of: $0) }
        let pointCellW = max(1, images.map { max(1, $0.size.width) }.max() ?? 1)
        let pointCellH = max(1, images.map { max(1, $0.size.height) }.max() ?? 1)
        let totalPointW = CGFloat(cols) * pointCellW + CGFloat(cols - 1) * spacing
        let totalPointH = CGFloat(rows) * pointCellH + CGFloat(rows - 1) * spacing

        let density = densityWithinBudget(
            compositeDensity(of: images, dims: dims),
            pointWidth: totalPointW,
            pointHeight: totalPointH
        )
        let cellW = pointCellW * density
        let cellH = pointCellH * density
        let pixelSpacing = spacing * density

        let totalW = CGFloat(cols) * cellW + CGFloat(cols - 1) * pixelSpacing
        let totalH = CGFloat(rows) * cellH + CGFloat(rows - 1) * pixelSpacing

        return renderCompositeBitmap(
            pixelWidth: Int(totalW.rounded()),
            pixelHeight: Int(totalH.rounded()),
            pointScale: density
        ) { _, _, h in
            for (index, img) in images.enumerated() {
                let r = index / cols
                let c = index % cols
                let pointSize = CGSize(
                    width: max(1, img.size.width),
                    height: max(1, img.size.height)
                )
                let scale = min(cellW / pointSize.width, cellH / pointSize.height)
                let drawW = pointSize.width * scale
                let drawH = pointSize.height * scale
                let cellX = CGFloat(c) * (cellW + pixelSpacing)
                let cellBottomY = CGFloat(h) - CGFloat(r + 1) * cellH - CGFloat(r) * pixelSpacing
                let destRect = NSRect(
                    x: cellX + (cellW - drawW) * 0.5,
                    y: cellBottomY + (cellH - drawH) * 0.5,
                    width: drawW,
                    height: drawH
                )
                img.draw(in: destRect, from: NSRect(origin: .zero, size: img.size), operation: .sourceOver, fraction: 1.0)
            }
        }
    }

    /// Renders a crop rectangle from a PDFPage using an explicit NSBitmapImageRep.
    /// Avoids lockFocus() 2.0x display backing multiplier (prevents 6x RAM spikes).
    /// Sets logical point size to 1x crop bounds while backing buffer holds 3x pixels (pastes at clean 100% scale in Notion).
    /// Fills solid white backing so transparent PDF figures don't turn black in Dark Mode.
    /// `backgroundFill` defaults to opaque page white, which is right for a page snip. Pass `nil` to keep
    /// the render transparent where the page paints nothing, for an isolated figure.
    public func renderRetinaCrop(
        page: PDFPage,
        visualCropRect: CGRect,
        scale: CGFloat = 3.0,
        backgroundFill: CGColor? = NativePDFExtractor.opaquePageWhite
    ) -> NSImage {
        let pixelW = max(2, Int((visualCropRect.width * scale).rounded()))
        let pixelH = max(2, Int((visualCropRect.height * scale).rounded()))
        let pointSize = NSSize(width: visualCropRect.width, height: visualCropRect.height)

        guard let (ctx, graphicsCtx) = Self.makeSRGBRenderContext(
            pixelWidth: pixelW, pixelHeight: pixelH, backgroundFill: backgroundFill
        ) else {
            return NSImage(size: visualCropRect.size)
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsCtx

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -visualCropRect.origin.x, y: -visualCropRect.origin.y)
        NativeFreeTextAnnotation.withOffscreenRendering {
            page.draw(with: .mediaBox, to: ctx)
        }

        NSGraphicsContext.restoreGraphicsState()

        return Self.makeRenderedImage(from: ctx, pointSize: pointSize) ?? NSImage(size: pointSize)
    }

    public func renderRetinaCrop(
        page: PDFPage,
        cropRect: CGRect,
        scale: CGFloat = 3.0,
        backgroundFill: CGColor? = NativePDFExtractor.opaquePageWhite
    ) -> NSImage {
        let transform = page.transform(for: .mediaBox)
        let visualCropRect = cropRect.applying(transform).standardized
        return renderRetinaCrop(
            page: page, visualCropRect: visualCropRect, scale: scale, backgroundFill: backgroundFill
        )
    }

    /// Renders a full PDF page at Retina supersampling in rotated display space with explicit pixel backing.
    public func renderRetinaPage(
        page: PDFPage,
        scale: CGFloat = 2.0,
        backgroundFill: CGColor? = NativePDFExtractor.opaquePageWhite
    ) -> NSImage {
        let displayRect = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
        let pixelW = max(2, Int((displayRect.width * scale).rounded()))
        let pixelH = max(2, Int((displayRect.height * scale).rounded()))

        let pointSize = NSSize(width: displayRect.width, height: displayRect.height)
        guard let (ctx, graphicsCtx) = Self.makeSRGBRenderContext(
            pixelWidth: pixelW, pixelHeight: pixelH, backgroundFill: backgroundFill
        ) else {
            return NSImage(size: displayRect.size)
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsCtx

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -displayRect.origin.x, y: -displayRect.origin.y)
        NativeFreeTextAnnotation.withOffscreenRendering {
            page.draw(with: .mediaBox, to: ctx)
        }

        NSGraphicsContext.restoreGraphicsState()

        return Self.makeRenderedImage(from: ctx, pointSize: pointSize) ?? NSImage(size: pointSize)
    }

    public func renderRetinaCGImage(
        page: PDFPage,
        scale: CGFloat = 1.5,
        backgroundFill: CGColor? = NativePDFExtractor.opaquePageWhite
    ) -> CGImage? {
        let displayRect = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
        let pixelW = max(2, Int((displayRect.width * scale).rounded()))
        let pixelH = max(2, Int((displayRect.height * scale).rounded()))

        guard let (ctx, graphicsCtx) = Self.makeSRGBRenderContext(
            pixelWidth: pixelW, pixelHeight: pixelH, backgroundFill: backgroundFill
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsCtx

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -displayRect.origin.x, y: -displayRect.origin.y)
        NativeFreeTextAnnotation.withOffscreenRendering {
            page.draw(with: .mediaBox, to: ctx)
        }

        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }

    /// A clipped page can still contain every photo and text run outside the crop. Never publish it directly.
    public func extractVectorPDFSlice(from page: PDFPage, pdfRect: CGRect, ignoreAnnotations: Bool = false) -> Data? {
        let transform = page.transform(for: .mediaBox)
        let visualRect = pdfRect.applying(transform).standardized
        guard visualRect.width > 1 && visualRect.height > 1 else { return nil }
        var destBox = CGRect(origin: .zero, size: visualRect.size)
        let mutableData = NSMutableData()
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData),
              let pdfCtx = CGContext(consumer: consumer, mediaBox: &destBox, nil) else {
            return nil
        }
        pdfCtx.beginPDFPage(nil)
        pdfCtx.saveGState()
        pdfCtx.clip(to: destBox)
        pdfCtx.translateBy(x: -visualRect.origin.x, y: -visualRect.origin.y)
        if ignoreAnnotations, let pageRef = NativePDFPage.effectivePageRef(for: page) {
            let visualMediaBox = page.bounds(for: .mediaBox).applying(transform).standardized
            let drawTransform = pageRef.getDrawingTransform(.mediaBox, rect: visualMediaBox, rotate: 0, preserveAspectRatio: true)
            pdfCtx.concatenate(drawTransform)
            pdfCtx.drawPDFPage(pageRef)
        } else {
            NativeFreeTextAnnotation.withOffscreenRendering {
                page.draw(with: .mediaBox, to: pdfCtx)
            }
        }
        pdfCtx.restoreGState()
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()
        return FigureVectorExport.isolatedPaths(from: mutableData as Data, box: destBox)
    }

    /// A single visual line reconstructed from PDFKit's raw `selectionsByLine()` fragments by
    /// stripping stray mid-word newlines, deduplicating overlapping fragments (e.g. duplicate `"c\n."`),
    /// and merging horizontally adjacent same-row fragments while preserving wide table column gutters.
    public struct HealedVisualLine {
        public struct Segment {
            public let selection: PDFSelection
            public let pageRect: CGRect
            public let text: String
            public let rangeInLine: NSRange
            /// Maps each UTF-16 index in `text` back to its UTF-16 offset in `selection.string`.
            public let rawUTF16Offsets: [Int]
        }

        public let text: String
        public let pageRect: CGRect
        public let segments: [Segment]
    }

    /// Cleans stray `\u{FFFC}` and mid-word `\r`/`\n` inside a single PDFKit line fragment while
    /// preserving a UTF-16 offset map back to the raw string and recording leading/trailing horizontal spaces.
    private static func cleanSingleLineFragmentText(_ raw: String) -> (
        cleaned: String,
        rawOffsets: [Int],
        hadLeadingSpace: Bool,
        hadTrailingSpace: Bool
    ) {
        let units = Array(raw.utf16)
        let n = units.count
        guard n > 0 else { return ("", [], false, false) }

        func isHorizSpace(_ u: UInt16) -> Bool { u == 32 || u == 9 || u == 0x00A0 }
        func isNewline(_ u: UInt16) -> Bool { u == 10 || u == 13 }
        func isPunctNoSpaceBefore(_ u: UInt16) -> Bool {
            switch u {
            case 46, 44, 59, 58, 33, 63, 41, 93, 125, 37, 39, 0x2019: return true // . , ; : ! ? ) ] } % ' ’
            default: return false
            }
        }
        func isASCIILetter(_ u: UInt16) -> Bool {
            (u >= 65 && u <= 90) || (u >= 97 && u <= 122)
        }
        func isASCIILower(_ u: UInt16) -> Bool {
            u >= 97 && u <= 122
        }

        var intermediateUnits: [UInt16] = []
        var intermediateOffsets: [Int] = []
        intermediateUnits.reserveCapacity(n)
        intermediateOffsets.reserveCapacity(n)

        var i = 0
        while i < n {
            let u = units[i]
            if u == 0xFFFC {
                i += 1
                continue
            }
            if isNewline(u) {
                let nlStart = i
                while i < n && isNewline(units[i]) { i += 1 }
                // Look at previous kept char and next non-newline char
                let prevChar = intermediateUnits.last
                let nextChar: UInt16? = (i < n) ? units[i] : nil
                if let p = prevChar, let nx = nextChar, !isHorizSpace(p), !isHorizSpace(nx) {
                    if isPunctNoSpaceBefore(nx) || (isASCIILetter(p) && isASCIILower(nx)) {
                        // Mid-word or pre-punctuation split (e.g. "etc\n.", "reprodu\nctive"): join directly
                        continue
                    } else {
                        intermediateUnits.append(32)
                        intermediateOffsets.append(nlStart)
                    }
                }
                continue
            }
            intermediateUnits.append(u)
            intermediateOffsets.append(i)
            i += 1
        }

        var start = 0
        var end = intermediateUnits.count
        var hadLeadingSpace = false
        var hadTrailingSpace = false
        while start < end && isHorizSpace(intermediateUnits[start]) {
            hadLeadingSpace = true
            start += 1
        }
        while end > start && isHorizSpace(intermediateUnits[end - 1]) {
            hadTrailingSpace = true
            end -= 1
        }
        guard start < end else { return ("", [], hadLeadingSpace, hadTrailingSpace) }

        let trimmedUnits = Array(intermediateUnits[start..<end])
        let trimmedOffsets = Array(intermediateOffsets[start..<end])
        let cleaned = String(utf16CodeUnits: trimmedUnits, count: trimmedUnits.count)
        return (cleaned, trimmedOffsets, hadLeadingSpace, hadTrailingSpace)
    }

    /// Reconstructs healed visual lines for `page` from PDFKit's `selectionsByLine()`,
    /// deduplicating overlapping fragments and merging touching/word-spaced same-row pieces
    /// while leaving wide multi-column table gutters separate.
    public static func healedVisualLines(for page: PDFPage) -> [HealedVisualLine] {
        let mediaBox = page.bounds(for: .mediaBox)
        guard mediaBox.width > 0 && mediaBox.height > 0 else { return [] }
        guard let wholeSelection = page.selection(for: mediaBox) else { return [] }
        let lineSelections = wholeSelection.selectionsByLine()
        guard !lineSelections.isEmpty else { return [] }

        // Lines are grouped as they appear on screen. On a page with `/Rotate`, PowerPoint's
        // exports among them, each line is a tall narrow strip in page space, and grouping those
        // by page y merged every line of similar length into one "row" — a hotspot spanning a
        // whole slide body that the editor then treated as a single line. Grouping in display
        // space and reporting in page space fixes that without changing anything on an upright
        // page, where the display transform is only a translation.
        let toDisplay = page.transform(for: .mediaBox)

        struct RawFrag {
            let selection: PDFSelection
            let pageRect: CGRect
            /// The same rect on screen: what reading order and row grouping are judged on.
            let layoutRect: CGRect
            let text: String
            let rawOffsets: [Int]
            let hadLeadingSpace: Bool
            let hadTrailingSpace: Bool
        }

        var frags: [RawFrag] = []
        frags.reserveCapacity(lineSelections.count)
        for sel in lineSelections {
            guard let rawStr = sel.string, !rawStr.isEmpty else { continue }
            let cleaned = cleanSingleLineFragmentText(rawStr)
            guard !cleaned.cleaned.isEmpty else { continue }
            let b = sel.bounds(for: page)
            guard !b.isNull, b.width > 0.5, b.height > 1.0 else { continue }
            frags.append(RawFrag(
                selection: sel,
                pageRect: b,
                layoutRect: b.applying(toDisplay).standardized,
                text: cleaned.cleaned,
                rawOffsets: cleaned.rawOffsets,
                hadLeadingSpace: cleaned.hadLeadingSpace,
                hadTrailingSpace: cleaned.hadTrailingSpace
            ))
        }
        guard !frags.isEmpty else { return [] }

        // Sort top-to-bottom in PDF page coordinates (higher midY is higher on page), then left-to-right
        frags.sort { a, b in
            let minH = min(a.layoutRect.height, b.layoutRect.height)
            if abs(a.layoutRect.midY - b.layoutRect.midY) <= max(2.0, minH * 0.35) {
                if abs(a.layoutRect.minX - b.layoutRect.minX) > 0.5 {
                    return a.layoutRect.minX < b.layoutRect.minX
                }
                return a.layoutRect.width > b.layoutRect.width
            }
            return a.layoutRect.midY > b.layoutRect.midY
        }

        // Partition into visual rows
        var rows: [[RawFrag]] = []
        for frag in frags {
            var placed = false
            for rIdx in stride(from: rows.count - 1, through: max(0, rows.count - 4), by: -1) {
                guard let rep = rows[rIdx].first else { continue }
                let minH = min(rep.layoutRect.height, frag.layoutRect.height)
                let maxH = max(rep.layoutRect.height, frag.layoutRect.height)
                if maxH <= minH * 2.4 && abs(rep.layoutRect.midY - frag.layoutRect.midY) <= max(2.0, minH * 0.38) {
                    rows[rIdx].append(frag)
                    placed = true
                    break
                }
            }
            if !placed {
                rows.append([frag])
            }
        }

        // Sort rows top-to-bottom
        rows.sort { ($0.first?.layoutRect.midY ?? 0) > ($1.first?.layoutRect.midY ?? 0) }

        var healedLines: [HealedVisualLine] = []
        for row in rows {
            // Sort left-to-right within the row; wider fragments first on equal X so dedup keeps the superset
            let sortedRow = row.sorted { a, b in
                if abs(a.layoutRect.minX - b.layoutRect.minX) > 0.5 {
                    return a.layoutRect.minX < b.layoutRect.minX
                }
                return a.layoutRect.width > b.layoutRect.width
            }

            // 1. Deduplicate contained / heavily overlapping duplicate fragments (e.g. 3x duplicate "c\n." inside "etc\n.")
            var deduped: [RawFrag] = []
            for frag in sortedRow {
                var skip = false
                if let lastIdx = deduped.indices.last {
                    let prev = deduped[lastIdx]
                    let hOverlap = min(prev.layoutRect.maxX, frag.layoutRect.maxX) - max(prev.layoutRect.minX, frag.layoutRect.minX)
                    let minW = max(1.0, min(prev.layoutRect.width, frag.layoutRect.width))
                    if hOverlap >= minW * 0.65 {
                        let prevNorm = prev.text.lowercased().replacingOccurrences(of: " ", with: "")
                        let fragNorm = frag.text.lowercased().replacingOccurrences(of: " ", with: "")
                        if prevNorm == fragNorm || prevNorm.contains(fragNorm) ||
                            (frag.layoutRect.minX >= prev.layoutRect.minX - 1.0 && frag.layoutRect.maxX <= prev.layoutRect.maxX + 1.0 && frag.text.count <= prev.text.count) {
                            skip = true
                        } else if fragNorm.contains(prevNorm) && frag.text.count > prev.text.count {
                            deduped[lastIdx] = frag
                            skip = true
                        }
                    }
                }
                if !skip {
                    deduped.append(frag)
                }
            }

            // 2. Merge adjacent horizontal fragments on this row (splitting only at wide table column gutters)
            var currentText = ""
            var currentRect = CGRect.null
            var currentSegments: [HealedVisualLine.Segment] = []
            var prevFrag: RawFrag? = nil

            func flushCurrent() {
                if !currentSegments.isEmpty && !currentText.isEmpty {
                    healedLines.append(HealedVisualLine(
                        text: currentText,
                        pageRect: currentRect,
                        segments: currentSegments
                    ))
                }
                currentText = ""
                currentRect = .null
                currentSegments = []
                prevFrag = nil
            }

            for frag in deduped {
                if let prev = prevFrag {
                    let lineH = max(6.0, min(prev.layoutRect.height, frag.layoutRect.height))
                    let gapPts = frag.layoutRect.minX - prev.layoutRect.maxX
                    if gapPts > lineH * 1.65 {
                        // Wide column gutter: keep separate table columns
                        flushCurrent()
                    } else {
                        let sep: String
                        if gapPts <= lineH * 0.12 {
                            sep = (prev.hadTrailingSpace || frag.hadLeadingSpace) ? " " : ""
                        } else {
                            sep = " "
                        }
                        currentText += sep
                        let startUTF16 = (currentText as NSString).length
                        currentText += frag.text
                        let segLen = (frag.text as NSString).length
                        currentRect = currentRect.union(frag.pageRect)
                        currentSegments.append(HealedVisualLine.Segment(
                            selection: frag.selection,
                            pageRect: frag.pageRect,
                            text: frag.text,
                            rangeInLine: NSRange(location: startUTF16, length: segLen),
                            rawUTF16Offsets: frag.rawOffsets
                        ))
                        prevFrag = frag
                        continue
                    }
                }
                currentText = frag.text
                currentRect = frag.pageRect
                currentSegments = [HealedVisualLine.Segment(
                    selection: frag.selection,
                    pageRect: frag.pageRect,
                    text: frag.text,
                    rangeInLine: NSRange(location: 0, length: (frag.text as NSString).length),
                    rawUTF16Offsets: frag.rawOffsets
                )]
                prevFrag = frag
            }
            flushCurrent()
        }

        return healedLines
    }

    /// Pure native Swift text block extractor using PDFPage selections.
    /// Heals mid-word line splits, deduplicates overlapping fragments, strips object replacement characters (\u{FFFC}),
    /// and groups adjacent lines into paragraphs.
    public func extractTextBlocks(for page: PDFPage, pageIndex: Int) -> [Hotspot] {
        let mediaBox = page.bounds(for: .mediaBox)
        guard mediaBox.width > 0 && mediaBox.height > 0 else { return [] }

        let healed = Self.healedVisualLines(for: page)
        guard !healed.isEmpty else { return [] }

        struct LineItem {
            let rect: CGRect
            let text: String
            /// False for rendering mode 3 or 7: a scanned page's OCR layer, which paints nothing.
            let paintsInk: Bool
        }

        // Rendering mode lives in the content stream, not in PDFKit's selections, so the page's own
        // operators decide whether a line is a visible label or an invisible OCR box. One scan per
        // page; with no scan available every line counts as visible, which is what this did before.
        let shownText: [PDFImageScanner.TextBaseline] = {
            guard let pageRef = NativePDFPage.effectivePageRef(for: page) else { return [] }
            let scanner = PDFImageScanner()
            _ = scanner.scan(pageRef: pageRef)
            return scanner.textBaselines
        }()

        func paintsInk(_ pageRect: CGRect) -> Bool {
            guard !shownText.isEmpty else { return true }
            // A baseline sits on the line's lower edge, so the probe is generous downwards.
            let probe = pageRect.insetBy(dx: -1.0, dy: -2.0)
            let inside = shownText.filter { probe.contains($0.point) }
            // Nothing matched, so this line cannot be shown to be invisible.
            guard !inside.isEmpty else { return true }
            return inside.contains { $0.paintsInk }
        }

        // Paragraphs are grouped as the page is seen, top-left normalized in display space, and
        // converted back to the page's own space at the end. On an upright page the two are the
        // same; on a rotated one this is what keeps lines stacking down the screen instead of
        // across the page.
        let toDisplay = page.transform(for: .mediaBox)
        let displayBox = mediaBox.applying(toDisplay).standardized
        guard displayBox.width > 0, displayBox.height > 0 else { return [] }

        var lineItems: [LineItem] = []
        for line in healed {
            let b = line.pageRect.applying(toDisplay).standardized
            let nx = max(0.0, (b.origin.x - displayBox.origin.x) / displayBox.width)
            let ny = max(0.0, (displayBox.height - (b.origin.y - displayBox.origin.y) - b.height) / displayBox.height)
            let nw = min(1.0 - nx, b.width / displayBox.width)
            let nh = min(1.0 - ny, b.height / displayBox.height)
            if nw > 0.03 && nh > 0.010 {
                lineItems.append(LineItem(
                    rect: CGRect(x: nx, y: ny, width: nw, height: nh),
                    text: line.text,
                    paintsInk: paintsInk(line.pageRect)
                ))
            }
        }

        guard !lineItems.isEmpty else { return [] }

        var blocks: [(rect: CGRect, text: String, paintsInk: Bool)] = []
        var currentBlock: (rect: CGRect, text: String, paintsInk: Bool)? = nil

        for item in lineItems {
            if let curr = currentBlock {
                let lineSpacing = item.rect.origin.y - (curr.rect.origin.y + curr.rect.height)
                let leftAlignDiff = abs(item.rect.origin.x - curr.rect.origin.x)
                if lineSpacing >= -0.005 && lineSpacing <= 0.025 && leftAlignDiff <= 0.08 {
                    let newX = min(curr.rect.origin.x, item.rect.origin.x)
                    let newY = curr.rect.origin.y
                    let newR = max(curr.rect.origin.x + curr.rect.width, item.rect.origin.x + item.rect.width)
                    let newB = item.rect.origin.y + item.rect.height
                    let combinedRect = CGRect(x: newX, y: newY, width: newR - newX, height: newB - newY)
                    
                    // Check if next line is a bullet or numbered list item
                    let isListItem: Bool = {
                        let t = item.text.trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("•") || t.hasPrefix("- ") || t.hasPrefix("– ") || t.hasPrefix("— ") ||
                           t.hasPrefix("* ") || t.hasPrefix("▪") || t.hasPrefix("▸") || t.hasPrefix("◦") {
                            return true
                        }
                        if t.range(of: #"^(\d+|[a-zA-Z])[\.\)]\s"#, options: .regularExpression) != nil {
                            return true
                        }
                        return false
                    }()
                    
                    let separator: String
                    var prevText = curr.text
                    if isListItem {
                        separator = "\n"
                    } else if (prevText.hasSuffix("-") || prevText.hasSuffix("\u{00AD}")) && item.text.first?.isLowercase == true {
                        // Heal hyphenated word split across lines (e.g. "cardio-" + "megaly" -> "cardiomegaly")
                        prevText.removeLast()
                        separator = ""
                    } else {
                        separator = " "
                    }
                    
                    let combinedText = prevText + separator + item.text
                    // A block counts as visible if any of its lines paints: being conservative
                    // here keeps a real label clickable even if one of its lines reads oddly.
                    currentBlock = (combinedRect, combinedText, curr.paintsInk || item.paintsInk)
                    continue
                } else {
                    blocks.append(curr)
                    currentBlock = (item.rect, item.text, item.paintsInk)
                }
            } else {
                currentBlock = (item.rect, item.text, item.paintsInk)
            }
        }
        if let curr = currentBlock {
            blocks.append(curr)
        }

        // Back from display space to the page's normalized top-left space, which is what a
        // hotspot stores.
        let fromDisplay = toDisplay.inverted()
        func pageNormalized(_ displayNormalized: CGRect) -> CGRect {
            let display = CGRect(
                x: displayBox.minX + displayNormalized.minX * displayBox.width,
                y: displayBox.maxY - (displayNormalized.minY + displayNormalized.height) * displayBox.height,
                width: displayNormalized.width * displayBox.width,
                height: displayNormalized.height * displayBox.height
            )
            let pageRect = display.applying(fromDisplay).standardized
            return CGRect(
                x: (pageRect.minX - mediaBox.minX) / mediaBox.width,
                y: (mediaBox.maxY - pageRect.maxY) / mediaBox.height,
                width: pageRect.width / mediaBox.width,
                height: pageRect.height / mediaBox.height
            )
        }

        return blocks.map { displayBlock in
            let b = (rect: pageNormalized(displayBlock.rect), text: displayBlock.text, paintsInk: displayBlock.paintsInk)
            return Hotspot(
                pageIndex: pageIndex,
                x: CGFloat(round(b.rect.origin.x * 10000) / 10000),
                y: CGFloat(round(b.rect.origin.y * 10000) / 10000),
                width: CGFloat(round(b.rect.size.width * 10000) / 10000),
                height: CGFloat(round(b.rect.size.height * 10000) / 10000),
                kind: .text,
                text: b.text,
                isInvisibleOCR: !b.paintsInk
            )
        }
    }

    /// Strips object replacement characters (\u{FFFC}) representing embedded images
    /// and groups adjacent lines into paragraphs across all pages.
    public func extractTextBlocksNatively(from document: PDFDocument) -> [Int: [Hotspot]] {
        var results: [Int: [Hotspot]] = [:]
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let spots = extractTextBlocks(for: page, pageIndex: pageIndex)
            if !spots.isEmpty {
                results[pageIndex] = spots
            }
        }
        return results
    }

    /// Dumps all native images and figures from a PDF into an auto-created subfolder without any CLI tools.
    /// Runs 100% offline using Quartz PDF scanning with 3× Retina supersampling fallback.
    @concurrent
    public func exportAllNativeImages(
        from sourceURL: URL,
        destinationDir: URL? = nil,
        password: String? = nil,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> (outputDirectory: URL, imageURLs: [URL]) {
        guard let doc = PDFDocument(url: sourceURL) else {
            throw NSError(domain: "NativePDFExtractor", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unable to open PDF document."])
        }
        if doc.isLocked && !doc.unlock(withPassword: password ?? "") {
            throw NSError(domain: "NativePDFExtractor", code: -1, userInfo: [NSLocalizedDescriptionKey: "This PDF is password-protected."])
        }

        let parentDir = destinationDir ?? sourceURL.deletingLastPathComponent()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        try Task.checkCancellation()
        // Only this operation's private staging directory may ever be removed.
        // A previous export can contain hand-edited material or unrelated files.
        let manager = FileManager.default
        try manager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let targetFolder = parentDir.appendingPathComponent(".ExtractInteract-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: targetFolder, withIntermediateDirectories: false)

        func publish(_ files: [URL]) throws -> (URL, [URL]) {
            let base = "\(baseName)_extracted_images"
            var suffix = 1
            while true {
                try Task.checkCancellation()
                let name = suffix == 1 ? base : "\(base) \(suffix)"
                let destination = parentDir.appendingPathComponent(name, isDirectory: true)
                do {
                    // Move without replacement. A racing export must pick the next suffix.
                    try manager.moveItem(at: targetFolder, to: destination)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    suffix += 1
                    continue
                }
                let result = files.map { destination.appendingPathComponent($0.lastPathComponent) }
                onProgress?(1.0, "Extracted \(result.count) images to \(name)")
                return (destination, result)
            }
        }

        let totalPages = doc.pageCount

        do {
            if totalPages <= 1 {
                var exportedURLs: [URL] = []
                var totalImagesExtracted = 0
                for pageIdx in 0..<totalPages {
                    try Task.checkCancellation()
                    guard let page = doc.page(at: pageIdx) else { throw CocoaError(.fileReadCorruptFile) }
                    let hotspots = imageHotspots(for: page, pageIndex: pageIdx)

                    for spot in hotspots {
                        try Task.checkCancellation()
                        if let image = extractImage(for: spot, on: page) {
                            let imgNum = String(format: "%03d", totalImagesExtracted + 1)
                            let pageNum = String(format: "%02d", pageIdx + 1)
                            let fileURL = targetFolder.appendingPathComponent("img_p\(pageNum)_\(imgNum).png")

                            if let pngData = image.pngData() {
                                try pngData.write(to: fileURL)
                                exportedURLs.append(fileURL)
                                totalImagesExtracted += 1
                            }
                        }
                    }

                    let progressFraction = Double(pageIdx + 1) / Double(max(1, totalPages))
                    onProgress?(progressFraction, "Processed page \(pageIdx + 1) of \(totalPages) (\(totalImagesExtracted) images found)...")
                }

                try Task.checkCancellation()
                return try publish(exportedURLs)
            }

            // Bounded multi-worker parallel figure export: each worker owns one isolated PDFDocument copy
            // and pulls pages dynamically while writing PNGs to temporary per-page files to cap RAM.
            struct ExportState {
                var nextPageIndex = 0
                var processedPages = 0
                var extractedCount = 0
                var tempURLsByPage: [Int: [URL]] = [:]
            }
            let stateLock = OSAllocatedUnfairLock(initialState: ExportState())
            let workerCount = min(totalPages, max(1, HardwareProfile.current.figureExportConcurrency))

            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<workerCount {
                    group.addTask {
                        guard let workerDoc = PDFDocument(url: sourceURL),
                              !workerDoc.isLocked || workerDoc.unlock(withPassword: password ?? ""),
                              workerDoc.pageCount == totalPages else { throw CocoaError(.fileReadCorruptFile) }

                        while true {
                            try Task.checkCancellation()
                            let pageIdx: Int? = stateLock.withLock { st in
                                guard st.nextPageIndex < totalPages else { return nil }
                                let current = st.nextPageIndex
                                st.nextPageIndex += 1
                                return current
                            }
                            guard let pageIdx else { break }

                            let producedTempURLs: [URL] = try autoreleasepool {
                                guard let page = workerDoc.page(at: pageIdx) else { throw CocoaError(.fileReadCorruptFile) }
                                let hotspots = self.imageHotspots(for: page, pageIndex: pageIdx)
                                var pageTempURLs: [URL] = []
                                for (spotIdx, spot) in hotspots.enumerated() {
                                    try Task.checkCancellation()
                                    if let image = self.extractImage(for: spot, on: page),
                                       let pngData = image.pngData() {
                                        let tmpURL = targetFolder.appendingPathComponent(".tmp_p\(pageIdx)_\(spotIdx).png")
                                        try pngData.write(to: tmpURL)
                                        pageTempURLs.append(tmpURL)
                                    }
                                }
                                return pageTempURLs
                            }

                            let progressSnapshot = stateLock.withLock { st -> (done: Int, found: Int) in
                                st.tempURLsByPage[pageIdx] = producedTempURLs
                                st.processedPages += 1
                                st.extractedCount += producedTempURLs.count
                                return (st.processedPages, st.extractedCount)
                            }
                            let fraction = Double(progressSnapshot.done) / Double(totalPages)
                            onProgress?(
                                fraction,
                                "Processed page \(progressSnapshot.done) of \(totalPages) (\(progressSnapshot.found) images found)..."
                            )
                        }
                    }
                }
                try await group.waitForAll()
            }

            try Task.checkCancellation()
            let tempMap = stateLock.withLock { $0.tempURLsByPage }
            var exportedURLs: [URL] = []
            var totalImagesExtracted = 0
            let fm = FileManager.default
            for pageIdx in 0..<totalPages {
                try Task.checkCancellation()
                guard let temps = tempMap[pageIdx] else { throw CocoaError(.fileReadCorruptFile) }
                let pageNum = String(format: "%02d", pageIdx + 1)
                for tmpURL in temps {
                    totalImagesExtracted += 1
                    let imgNum = String(format: "%03d", totalImagesExtracted)
                    let finalURL = targetFolder.appendingPathComponent("img_p\(pageNum)_\(imgNum).png")
                    try fm.moveItem(at: tmpURL, to: finalURL)
                    exportedURLs.append(finalURL)
                }
            }

            return try publish(exportedURLs)
        } catch {
            // The private folder is never an existing export.
            try? FileManager.default.removeItem(at: targetFolder)
            throw error
        }
    }

    #if DEBUG
    /// Optional pasteboard override for non-intrusive automated UI scenarios so tests never touch the user's real system clipboard.
    public nonisolated(unsafe) static var debugPasteboardOverride: NSPasteboard? =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? nil : .withUniqueName()
    #endif

    /// All Debug builds, previews and tests use a private board. Only manual Release supports cross-app paste.
    private nonisolated(unsafe) static let labPasteboard = NSPasteboard.withUniqueName()
    public static var activePasteboard: NSPasteboard {
        #if DEBUG
        return debugPasteboardOverride ?? labPasteboard
        #else
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil ||
            env["XCODE_RUNNING_FOR_PREVIEWS"] == "1" || NSClassFromString("XCTestCase") != nil {
            return labPasteboard
        }
        return .general
        #endif
    }

    /// Multi-typed pasteboard writer: registers lazy PNG, TIFF, and staged 1-file `.fileURL` promises
    /// in < 1 ms on the main thread while pre-warming PNG encoding + isolated disk staging off-thread.
    /// `isVectorSource` says the accompanying `vectorPDFData` is a true vector slice of the region
    /// rather than a rasterised page crop, which decides the pasteboard's type order.
    @discardableResult
    public func writeImageToPasteboard(
        _ image: NSImage,
        name: String = "extracted_figure",
        vectorPDFData: Data? = nil,
        isVectorSource: Bool = false,
        pdfPointSize: CGSize? = nil,
        normalizedCenter: CGPoint? = nil,
        sourcePageIndex: Int? = nil,
        sourceDocumentURL: URL? = nil,
        stagingDirectory: URL? = nil,
        pasteboard: NSPasteboard = NativePDFExtractor.activePasteboard
    ) -> Bool {
        // Resolve pixels before replacing the previous clipboard content.
        let cgImage = image.resolvedCGImage()
        let fallbackPNG = (cgImage == nil) ? image.pngData() : nil
        guard cgImage != nil || fallbackPNG != nil else { return false }
        let sanitizedRaw = name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = sanitizedRaw.isEmpty ? "extracted_figure" : sanitizedRaw
        let uniqueName = "\(safeName)_\(UUID().uuidString.prefix(6)).png"
        let clipboardDir = stagingDirectory ?? Self.defaultClipboardDirectory
        let stagedFileURL = clipboardDir.appendingPathComponent(uniqueName)

        clipboardLock.lock()
        clipboardGeneration &+= 1
        let myGeneration = clipboardGeneration
        clipboardLock.unlock()
        let imageDPI = cgImage.flatMap { NSImage.encodedDPI(pixelWidth: $0.width, pointWidth: image.size.width) }
        let provider = LazyClipboardImageProvider(
            cgImage: cgImage,
            fallbackPNGData: fallbackPNG,
            stagingDirectory: clipboardDir,
            stagedFileURL: stagedFileURL,
            dpi: imageDPI,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                self.clipboardLock.lock()
                let current = (self.clipboardGeneration == myGeneration)
                self.clipboardLock.unlock()
                return current
            }
        )

        let pbItem = NSPasteboardItem()
        // Type order decides what a receiving app picks, so it follows the provenance of what we
        // actually have. For a clean vector slice, `.pdf` first lets Keynote, Pages and Preview
        // paste true vectors that stay crisp at any zoom, with a Retina bitmap behind it for apps
        // that want pixels. For raster pixels the order is reversed and `.pdf` is omitted entirely,
        // because a PDF there would be a page crop with the slide background baked in — the
        // 72-DPI trap this ordering was introduced to avoid.
        if isVectorSource, let pdfData = vectorPDFData {
            pbItem.setData(pdfData, forType: .pdf)
            pbItem.setDataProvider(provider, forTypes: [.png, .tiff, .fileURL])
        } else {
            pbItem.setDataProvider(provider, forTypes: [.png, .tiff, .fileURL])
        }

        // AppKit may ask the provider for data during a write. Its staging
        // queue needs clipboardLock, so never hold it across pasteboard calls.
        pasteboard.clearContents()
        let accepted = pasteboard.writeObjects([pbItem])
        let changeCount = pasteboard.changeCount
        let currentActivePasteboard = Self.activePasteboard
        clipboardLock.lock()
        guard clipboardGeneration == myGeneration else {
            clipboardLock.unlock()
            return false
        }
        guard accepted else {
            clipboardProvider = nil
            clipboardPayload = nil
            clipboardChangeCount = -1
            clipboardLock.unlock()
            return false
        }
        clipboardProvider = provider
        clipboardChangeCount = (pasteboard === currentActivePasteboard) ? changeCount : -1
        if pasteboard === currentActivePasteboard, let cg = cgImage {
            clipboardPayload = CopiedFigurePayload(
                cgImage: cg,
                pdfPointSize: pdfPointSize,
                normalizedCenter: normalizedCenter,
                sourcePageIndex: sourcePageIndex,
                sourceDocumentURL: sourceDocumentURL,
                pasteboardChangeCount: changeCount
            )
        } else if pasteboard === currentActivePasteboard {
            clipboardPayload = nil
        }
        clipboardLock.unlock()

        provider.startPrewarming()
        return true
    }

    public static let supportedImageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "gif", "bmp"
    ]

    /// Decodes a local image file via ImageIO at full native pixel resolution (ignoring EXIF DPI shrink).
    public static func decodeFullResolutionImage(at url: URL) -> (image: NSImage, cgImage: CGImage)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return (NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), cg)
    }

    /// Returns true if `pasteboard` currently holds a pasteable image (internal figure, PNG/TIFF data, or image file).
    public func canPasteImage(from pasteboard: NSPasteboard = NativePDFExtractor.activePasteboard) -> Bool {
        if pasteboard === Self.activePasteboard {
            clipboardLock.lock()
            let payloadMatches = (clipboardPayload != nil && clipboardPayload?.pasteboardChangeCount == pasteboard.changeCount)
            clipboardLock.unlock()
            if payloadMatches { return true }
        }
        let types = pasteboard.types ?? []
        if types.contains(.png) || types.contains(.tiff) {
            return true
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           urls.contains(where: { Self.supportedImageFileExtensions.contains($0.pathExtension.lowercased()) }) {
            return true
        }
        return NSImage.canInit(with: pasteboard)
    }

    /// Reads the highest-resolution image from `pasteboard`.
    /// When the clipboard holds an in-app copied figure, returns the exact lossless `CGImage`,
    /// original PDF point dimensions, and normalized slide position. For external clipboards,
    /// decodes `.png` / `.tiff` / image file URLs via `CGImageSource` (never rasterizing `.pdf` at 72 DPI).
    public func readBestPasteboardImage(
        from pasteboard: NSPasteboard = NativePDFExtractor.activePasteboard
    ) -> (image: NSImage, cgImage: CGImage, pointSize: CGSize?, normalizedCenter: CGPoint?, sourcePageIndex: Int?, sourceDocumentURL: URL?)? {
        if pasteboard === Self.activePasteboard {
            clipboardLock.lock()
            let payload = clipboardPayload
            clipboardLock.unlock()
            if let payload, payload.pasteboardChangeCount == pasteboard.changeCount {
                let sz = payload.pdfPointSize ?? CGSize(width: payload.cgImage.width, height: payload.cgImage.height)
                let nsImg = NSImage(cgImage: payload.cgImage, size: sz)
                return (nsImg, payload.cgImage, payload.pdfPointSize, payload.normalizedCenter, payload.sourcePageIndex, payload.sourceDocumentURL)
            }
        }

        // Prefer lossless PNG, then TIFF via ImageIO to guarantee full native pixel dimensions
        for pbType in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: pbType),
               let src = CGImageSourceCreateWithData(data as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                return (nsImg, cg, nil, nil, nil, nil)
            }
        }

        // Image file URL copied from Finder or Figure Shelf
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
           let imgURL = urls.first(where: { Self.supportedImageFileExtensions.contains($0.pathExtension.lowercased()) }),
           let decoded = Self.decodeFullResolutionImage(at: imgURL) {
            return (decoded.image, decoded.cgImage, nil, nil, nil, nil)
        }

        // Last resort fallback (e.g. legacy bitmap pasteboard)
        if let nsImg = NSImage(pasteboard: pasteboard),
           let cg = nsImg.resolvedCGImage() {
            return (nsImg, cg, nil, nil, nil, nil)
        }
        return nil
    }

    /// Ensures any active lazy clipboard figure is materialized on `activePasteboard` before the app exits.
    public func flushClipboardBeforeTermination() {
        let pb = Self.activePasteboard
        clipboardLock.lock()
        let expectedChangeCount = clipboardChangeCount
        let activeProvider = clipboardProvider
        clipboardLock.unlock()

        guard activeProvider != nil, pb.changeCount == expectedChangeCount else { return }
        _ = pb.data(forType: .png)
        _ = pb.data(forType: .fileURL)
    }

    /// Extracts clean selectable text from a PDFPage, respecting the visible crop box.
    public func extractText(from page: PDFPage) -> String {
        let box = page.bounds(for: .cropBox)
        if let sel = page.selection(for: box), let s = sel.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

// MARK: - Lazy Clipboard & TIFF Providers

/// Supplies an image's PNG, TIFF, and 1-file staged `.fileURL` lazily to the pasteboard while
/// pre-warming PNG encoding and isolated disk staging on a high-priority background queue.
nonisolated public final class LazyClipboardImageProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let cgImage: CGImage?
    private let fallbackPNGData: Data?
    private let stagingDirectory: URL
    public let stagedFileURL: URL
    private let isStillCurrent: @Sendable () -> Bool
    /// True density of `cgImage` in DPI, written into every encoded representation so a 3x Retina
    /// figure pastes at its real physical size instead of being treated as 72 dpi by the receiver.
    private let dpi: Double?

    private let prewarmGroup = DispatchGroup()
    private let stateLock = NSLock()
    private var prewarmStarted = false
    private var encodedPNGData: Data?
    private var didStageFile = false

    public init(
        cgImage: CGImage?,
        fallbackPNGData: Data? = nil,
        stagingDirectory: URL,
        stagedFileURL: URL,
        dpi: Double? = nil,
        isStillCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        self.cgImage = cgImage
        self.fallbackPNGData = fallbackPNGData
        self.encodedPNGData = fallbackPNGData
        self.stagingDirectory = stagingDirectory
        self.stagedFileURL = stagedFileURL
        self.dpi = dpi
        self.isStillCurrent = isStillCurrent
    }

    public func startPrewarming() {
        stateLock.lock()
        guard !prewarmStarted else {
            stateLock.unlock()
            return
        }
        prewarmStarted = true
        stateLock.unlock()

        // Enter synchronously before async dispatch so immediate pasteboard queries never race ahead.
        prewarmGroup.enter()
        NativePDFExtractor.clipboardStagingQueue.async { [self] in
            defer { prewarmGroup.leave() }

            // Skip work cleanly if a newer clipboard copy has already superseded this one.
            guard isStillCurrent() else { return }

            let pngData: Data?
            if let existing = fallbackPNGData {
                pngData = existing
            } else if let cg = cgImage {
                pngData = NSImage.encodeImageData(cg, type: .png, dpi: dpi)
            } else {
                pngData = nil
            }

            var stagedOK = false
            if let pngData, isStillCurrent() {
                let fm = FileManager.default
                try? fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
                // Keep only the single current copied figure in Clipboard/ so Finder never scans multiple files.
                if let existingFiles = try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil, options: []) {
                    for oldURL in existingFiles where oldURL != stagedFileURL {
                        try? fm.removeItem(at: oldURL)
                    }
                }
                do {
                    try pngData.write(to: stagedFileURL, options: .atomic)
                    stagedOK = true
                } catch {
                    stagedOK = false
                }
            }

            stateLock.lock()
            self.encodedPNGData = pngData
            self.didStageFile = stagedOK
            stateLock.unlock()
        }
    }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .tiff {
            if let cg = cgImage, let tiff = NSImage.encodeImageData(cg, type: .tiff, dpi: dpi) {
                item.setData(tiff, forType: .tiff)
                return
            }
            prewarmGroup.wait()
            stateLock.lock()
            let png = encodedPNGData
            stateLock.unlock()
            if let png,
               let src = CGImageSourceCreateWithData(png as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
               let tiff = NSImage.encodeImageData(cg, type: .tiff, dpi: dpi) {
                item.setData(tiff, forType: .tiff)
            }
            return
        }

        startPrewarming()
        prewarmGroup.wait()

        stateLock.lock()
        let png = encodedPNGData
        let staged = didStageFile
        stateLock.unlock()

        if type == .png, let png {
            item.setData(png, forType: .png)
        } else if type == .fileURL, staged {
            item.setData(stagedFileURL.dataRepresentation, forType: .fileURL)
        }
    }
}

/// Supplies an image's TIFF data to the pasteboard only when a receiving app requests that type.
nonisolated public final class LazyTIFFPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    private let image: NSImage

    public init(image: NSImage) {
        self.image = image
    }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let data = image.tiffRepresentation else { return }
        item.setData(data, forType: .tiff)
    }
}

// MARK: - Hardware-Accelerated ImageIO PNG/TIFF Encoding

nonisolated public extension NSImage {
    /// Returns an immutable `CGImage` backing this `NSImage` when available without rasterizing or encoding.
    /// Picks the *highest-resolution* bitmap representation rather than the first one, so an image
    /// carrying both a Retina bitmap and a smaller proxy never silently encodes the proxy.
    func resolvedCGImage() -> CGImage? {
        let bitmapReps = self.representations.compactMap { $0 as? NSBitmapImageRep }
        if let rep = bitmapReps.max(by: { ($0.pixelsWide * $0.pixelsHigh) < ($1.pixelsWide * $1.pixelsHigh) }),
           let cg = rep.cgImage {
            return cg
        }
        return self.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Converts a pixel-to-point ratio into image-file DPI (72 dpi == 1 pixel per PDF point).
    /// Returns `nil` when the ratio cannot be determined, so no DPI metadata is written at all.
    static func encodedDPI(pixelWidth: Int, pointWidth: CGFloat) -> Double? {
        guard pixelWidth > 0, pointWidth > 0.01 else { return nil }
        let scale = Double(pixelWidth) / Double(pointWidth)
        guard scale.isFinite, scale > 0 else { return nil }
        return 72.0 * scale
    }

    /// Encodes a `CGImage` via native ImageIO without AppKit main-thread or `tiffRepresentation` overhead.
    /// Passing `dpi` writes `kCGImagePropertyDPIWidth`/`Height` (the PNG `pHYs` chunk) so a 3x Retina
    /// crop is placed at its true physical size by receiving apps instead of being treated as 72 dpi.
    static func encodeImageData(_ cgImage: CGImage, type: UTType, dpi: Double? = nil) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            type.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        var properties: CFDictionary?
        if let dpi, dpi > 0, dpi.isFinite {
            properties = [
                kCGImagePropertyDPIWidth: dpi,
                kCGImagePropertyDPIHeight: dpi
            ] as CFDictionary
        }
        CGImageDestinationAddImage(destination, cgImage, properties)
        return CGImageDestinationFinalize(destination) ? (mutableData as Data) : nil
    }

    /// This image's true pixel density as image-file DPI, derived from its backing pixel width
    /// against its logical point width (so a 450 px rep on a 150 pt image reports 216 dpi).
    func nativeDPI() -> Double? {
        guard let cg = resolvedCGImage() else { return nil }
        return Self.encodedDPI(pixelWidth: cg.width, pointWidth: size.width)
    }

    /// Generates high-performance, hardware-accelerated PNG data using ImageIO directly from the underlying CGImage.
    /// Completely avoids legacy `image.tiffRepresentation` intermediate allocations and AppKit overhead.
    /// The image's true density is written as DPI metadata so Retina crops paste at their real physical size.
    func pngData() -> Data? {
        if let cg = resolvedCGImage() {
            let dpi = Self.encodedDPI(pixelWidth: cg.width, pointWidth: size.width)
            if let data = Self.encodeImageData(cg, type: .png, dpi: dpi) {
                return data
            }
        }

        // Safe fallback to AppKit representation if CGImage extraction is unavailable.
        // `NSBitmapImageRep` derives the PNG `pHYs` chunk from `size` against `pixelsWide`,
        // so the point size is restored first to keep the density correct on this path too.
        if let tiff = self.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff) {
            if size.width > 0.01, size.height > 0.01 {
                rep.size = size
            }
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }
}

