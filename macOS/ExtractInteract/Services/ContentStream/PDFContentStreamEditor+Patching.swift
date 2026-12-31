import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import zlib
import os

nonisolated extension PDFContentStreamEditor {

    // MARK: - Content Stream Patching (Direct CTM Move / Resize / Delete)

    struct FormXObjectInfo {
        let objNum: Int
        let bbox: CGRect
        let matrix: CGAffineTransform
    }

    struct StreamPatchResult {
        let updatedContent: Data
        let extraObjects: [(objNum: Int, body: Data)]
        let addedXObjectRefs: [(name: String, objNum: Int)]
        let addedFontRefs: [(name: String, objNum: Int)]
        let removedTextOpCount: Int
        let matchedTextEditIndices: Set<Int>
        /// Set for a top-level page patch that carried text edits.
        var textEditVerdict: TextEditVerdict? = nil
    }

    struct TextStateSnapshot {
        var fontName: String = ""
        var fontSize: CGFloat = 12.0
        var leading: CGFloat = 0.0
        var charSpace: CGFloat = 0.0
        var wordSpace: CGFloat = 0.0
        var horizScale: CGFloat = 1.0
        var textRise: CGFloat = 0.0
        var renderingMode: Int = 0
    }

    struct MatchedTextOp {
        let op: String
        let byteRange: Range<Int>
        let replacementIfRemoved: Data
        let trm: CGAffineTransform
        let fontSize: CGFloat
        let horizScale: CGFloat
        let charSpace: CGFloat
        let wordSpace: CGFloat
        let metrics: PDFFontMetricsInfo?
        let operandTok: StreamToken
        let startPagePt: CGPoint
        var endPagePt: CGPoint
        let midGlyphY: CGFloat
        let baselineY: CGFloat
        let effHeight: CGFloat
        let advanceTextSpace: CGFloat
        let renderingMode: Int
        let btBlockID: Int
        let repositionedBeforeThisOp: Bool
        var hasUnpositionedFollowerInSameBT: Bool = false
        let isEIUnicodeRunBlock: Bool
    }

    struct ByteReplacement {
        let range: Range<Int>
        let replacement: Data
        let order: Int
    }

    struct ClipPathEntry {
        let path: CGPath
        let isEvenOdd: Bool
        let qDepth: Int
    }

    /// Returns true if `rect` extends outside any active clip polygon using exact path hit testing.
    static func wouldRectBeClipped(_ rect: CGRect, byClipPaths paths: [(path: CGPath, isEvenOdd: Bool)]) -> Bool {
        guard !paths.isEmpty else { return false }
        let dx = min(1.5, rect.width * 0.1)
        let dy = min(1.5, rect.height * 0.1)
        let samplePoints = [
            CGPoint(x: rect.minX + dx, y: rect.minY + dy),
            CGPoint(x: rect.maxX - dx, y: rect.minY + dy),
            CGPoint(x: rect.minX + dx, y: rect.maxY - dy),
            CGPoint(x: rect.maxX - dx, y: rect.maxY - dy),
            CGPoint(x: rect.midX, y: rect.midY)
        ]
        for (path, isEvenOdd) in paths {
            let rule: CGPathFillRule = isEvenOdd ? .evenOdd : .winding
            for pt in samplePoints where !path.contains(pt, using: rule) {
                return true
            }
        }
        return false
    }

    struct ClosedQFrameInfo {
        let qStart: Int
        let qEnd: Int
        let qDepth: Int
        let outerCTM: CGAffineTransform
        let introducedClip: Bool
        let clipRect: CGRect
        let drawCount: Int
        let hasOtherNonCTMOps: Bool
        let markedContentDepthAtOpen: Int
        let markedContentDepthAtClose: Int
    }

    struct VectorSpan {
        let byteRange: Range<Int>
        let rect: CGRect
        let enclosingSingleDrawSpan: Range<Int>?
        let escapeEndByte: Int?
        let escapeOuterCTM: CGAffineTransform
        let activeClipRect: CGRect
        let activeClipPaths: [ClipPathEntry]
        let prefixStateOps: Data
    }

    struct QFrame {
        let qTokenStart: Int
        let markedContentDepthAtOpen: Int
        var ctm: CGAffineTransform
        let outerCTM: CGAffineTransform
        var clipRect: CGRect
        var introducedClip: Bool = false
        var drawCount: Int = 0
        var hasOtherNonCTMOps: Bool = false
        var isBackgroundFillOnly: Bool = false
        var directDoTokenIndices: [Int] = []
        var descendantDoTokenIndices: [Int] = []
        var descendantVectorIndices: [Int] = []
    }

    struct MatchedDoOp {
        let tokenIndex: Int
        let drawOrder: Int
        let name: String
        let xobjectNameRange: Range<Int>
        let doEnd: Int
        let ctmAtDo: CGAffineTransform
        let baseCTMWithoutFormMatrix: CGAffineTransform
        let drawnRect: CGRect
        let visibleClippedRect: CGRect
        let activeClipRect: CGRect
        var activeClipPaths: [(path: CGPath, isEvenOdd: Bool)]
        var allClipEntries: [ClipPathEntry]
        var flatNoClipSpan: Range<Int>?
        var flatNoClipOuterCTM: CGAffineTransform
        var tightClipQSpan: Range<Int>?
        var tightClipOuterCTM: CGAffineTransform
        var escapeQEnd: Int?
        var escapeOuterCTM: CGAffineTransform
    }

    static func patchContentStream(
        _ streamData: Data,
        precomputedTokens: [StreamToken]? = nil,
        precomputedFontMetrics: [String: PDFFontMetricsInfo]? = nil,
        cacheHandle: DocumentCacheHandle? = nil,
        plan: PageEditPlan,
        formInfos: [String: FormXObjectInfo],
        existingResourceDictData: Data?,
        nextObjNum: inout Int,
        parser: inout PDFIncrementalFile,
        formRecursionDepth: Int = 0
    ) -> StreamPatchResult? {
        let bytes = [UInt8](streamData)
        let tokens = precomputedTokens ?? tokenizeContentStream(bytes)

        var ctm = CGAffineTransform.identity
        var stack: [QFrame] = []
        var operands: [StreamToken] = []
        var doOccurrences: [MatchedDoOp] = []
        var vectorSpans: [VectorSpan] = []

        // Path & clip tracking matching PDF 1.7 graphics state stack
        var pendingPathRect: CGRect? = nil
        var pendingPathBounds: CGRect? = nil
        var pendingPathStartByte: Int? = nil
        var pendingPathCurveCount: Int = 0
        var pendingCGPath: CGMutablePath? = nil

        var activeClipRect: CGRect = .null // .null means unclipped whole page
        var clipStack: [CGRect] = []
        var activeClipPaths: [ClipPathEntry] = []
        var clipPathStack: [[ClipPathEntry]] = []
        var backgroundEndByte = 0
        var seenTextOrXObject = false
        var currentFillCmd: String = "0 0 0 rg"
        var currentStrokeCmd: String = "0 0 0 RG"
        var currentLineWidthCmd: String = "1 w"
        var gsStack: [(fill: String, stroke: String, lw: String)] = []

        var drawOrderCounter = 0
        var closedFramesForDo: [Int: [ClosedQFrameInfo]] = [:]
        var vectorEscapeCandidates: [Int: [(qEnd: Int, outerCTM: CGAffineTransform, introducedClip: Bool, singleSpan: Range<Int>?, balancedBDC: Bool)]] = [:]

        // PDF Text State tracking (activated only when `plan.textEdits` is non-empty for zero overhead on figure-only edits)
        let trackTextOps = !plan.textEdits.isEmpty
        let fontMetrics: [String: PDFFontMetricsInfo] = trackTextOps
            ? (precomputedFontMetrics ?? loadFontMetrics(resourcesData: existingResourceDictData, parser: &parser))
            : [:]
        var textState = TextStateSnapshot()
        var textStateStack: [TextStateSnapshot] = []
        var textMatrix = CGAffineTransform.identity
        var lineMatrix = CGAffineTransform.identity
        var matchedTextOps: [MatchedTextOp] = []
        var btBlockID = 0
        var repositionedSinceLastTextOp = true
        var strayDepthZeroQTokens: [Range<Int>] = []

        // Track our own `/EIUnicodeRun` marked-content blocks so re-editing strips both vector glyph paths and paired `3 Tr` text cleanly
        var markedContentDepth = 0
        var activeEIUnicodeRunDepth: Int? = nil
        var activeEIUnicodeStartByte: Int? = nil
        var activeEIUnicodeStartStackCount: Int = 0
        var activeEIUnicodeInnerOp: MatchedTextOp? = nil
        var pendingCloseEIUnicodeQ: (qDepth: Int, startByte: Int, innerOp: MatchedTextOp)? = nil

        func expandPendingBounds(with point: CGPoint) {
            if let existing = pendingPathBounds {
                pendingPathBounds = CGRect(
                    x: min(existing.minX, point.x),
                    y: min(existing.minY, point.y),
                    width: max(existing.maxX, point.x) - min(existing.minX, point.x),
                    height: max(existing.maxY, point.y) - min(existing.minY, point.y)
                )
            } else {
                pendingPathBounds = CGRect(origin: point, size: .zero)
            }
        }

        func clearPendingPath() {
            pendingPathRect = nil
            pendingPathBounds = nil
            pendingPathStartByte = nil
            pendingPathCurveCount = 0
            pendingCGPath = nil
        }

        let numOpsNeededForColor = Set(["rg", "RG", "g", "G", "k", "K", "sc", "SC", "scn", "SCN", "w", "J", "j", "M"])

        for tok in tokens {
            guard tok.kind == .word, let op = tok.string(in: bytes) else {
                operands.append(tok)
                continue
            }

            switch op {
            case "q":
                stack.append(QFrame(
                    qTokenStart: tok.range.lowerBound,
                    markedContentDepthAtOpen: markedContentDepth,
                    ctm: ctm,
                    outerCTM: ctm,
                    clipRect: activeClipRect
                ))
                clipStack.append(activeClipRect)
                clipPathStack.append(activeClipPaths)
                gsStack.append((currentFillCmd, currentStrokeCmd, currentLineWidthCmd))
                if trackTextOps { textStateStack.append(textState) }
                operands.removeAll(keepingCapacity: true)

            case "Q":
                if stack.isEmpty {
                    strayDepthZeroQTokens.append(tok.range)
                } else if let closed = stack.popLast() {
                    ctm = closed.ctm
                    activeClipRect = clipStack.popLast() ?? .null
                    activeClipPaths = clipPathStack.popLast() ?? []
                    if closed.isBackgroundFillOnly && stack.isEmpty && !seenTextOrXObject {
                        backgroundEndByte = max(backgroundEndByte, tok.range.upperBound)
                    }
                    if let prevGS = gsStack.popLast() {
                        currentFillCmd = prevGS.fill
                        currentStrokeCmd = prevGS.stroke
                        currentLineWidthCmd = prevGS.lw
                    }
                    if trackTextOps, let prevTS = textStateStack.popLast() {
                        textState = prevTS
                    }
                    if let pending = pendingCloseEIUnicodeQ, stack.count == pending.qDepth {
                        let inner = pending.innerOp
                        matchedTextOps.append(MatchedTextOp(
                            op: inner.op,
                            byteRange: pending.startByte..<tok.range.upperBound,
                            replacementIfRemoved: Data(" ".utf8),
                            trm: inner.trm,
                            fontSize: inner.fontSize,
                            horizScale: inner.horizScale,
                            charSpace: inner.charSpace,
                            wordSpace: inner.wordSpace,
                            metrics: inner.metrics,
                            operandTok: inner.operandTok,
                            startPagePt: inner.startPagePt,
                            endPagePt: inner.endPagePt,
                            midGlyphY: inner.midGlyphY,
                            baselineY: inner.baselineY,
                            effHeight: inner.effHeight,
                            advanceTextSpace: inner.advanceTextSpace,
                            renderingMode: 0,
                            btBlockID: -1,
                            repositionedBeforeThisOp: true,
                            isEIUnicodeRunBlock: true
                        ))
                        pendingCloseEIUnicodeQ = nil
                    }
                    let info = ClosedQFrameInfo(
                        qStart: closed.qTokenStart,
                        qEnd: tok.range.upperBound,
                        qDepth: stack.count,
                        outerCTM: closed.outerCTM,
                        introducedClip: closed.introducedClip,
                        clipRect: closed.clipRect,
                        drawCount: closed.drawCount,
                        hasOtherNonCTMOps: closed.hasOtherNonCTMOps,
                        markedContentDepthAtOpen: closed.markedContentDepthAtOpen,
                        markedContentDepthAtClose: markedContentDepth
                    )
                    for doIdx in closed.descendantDoTokenIndices {
                        closedFramesForDo[doIdx, default: []].append(info)
                    }
                    let balancedBDC = (closed.markedContentDepthAtOpen == markedContentDepth)
                    for vIdx in closed.descendantVectorIndices {
                        let singleSpan = (balancedBDC && closed.drawCount == 1 && !closed.hasOtherNonCTMOps)
                            ? (closed.qTokenStart..<tok.range.upperBound)
                            : nil
                        vectorEscapeCandidates[vIdx, default: []].append(
                            (tok.range.upperBound, closed.outerCTM, closed.introducedClip, singleSpan, balancedBDC)
                        )
                    }
                }
                clearPendingPath()
                operands.removeAll(keepingCapacity: true)

            case "cm":
                if operands.count >= 6,
                   let a = operands[operands.count - 6].number(in: bytes),
                   let b = operands[operands.count - 5].number(in: bytes),
                   let c = operands[operands.count - 4].number(in: bytes),
                   let d = operands[operands.count - 3].number(in: bytes),
                   let tx = operands[operands.count - 2].number(in: bytes),
                   let ty = operands[operands.count - 1].number(in: bytes) {
                    let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
                    ctm = m.concatenating(ctm)
                }
                operands.removeAll(keepingCapacity: true)

            case "re":
                if operands.count >= 4,
                   let x = operands[operands.count - 4].number(in: bytes),
                   let y = operands[operands.count - 3].number(in: bytes),
                   let w = operands[operands.count - 2].number(in: bytes),
                   let h = operands[operands.count - 1].number(in: bytes) {
                    if pendingPathStartByte == nil {
                        pendingPathStartByte = operands[operands.count - 4].range.lowerBound
                    }
                    let raw = CGRect(x: x, y: y, width: w, height: h)
                    pendingPathRect = raw
                    let tr = raw.applying(ctm).standardized
                    if let ex = pendingPathBounds {
                        pendingPathBounds = ex.union(tr)
                    } else {
                        pendingPathBounds = tr
                    }
                    let path = pendingCGPath ?? { let p = CGMutablePath(); pendingCGPath = p; return p }()
                    let p0 = CGPoint(x: x, y: y).applying(ctm)
                    let p1 = CGPoint(x: x + w, y: y).applying(ctm)
                    let p2 = CGPoint(x: x + w, y: y + h).applying(ctm)
                    let p3 = CGPoint(x: x, y: y + h).applying(ctm)
                    path.move(to: p0)
                    path.addLine(to: p1)
                    path.addLine(to: p2)
                    path.addLine(to: p3)
                    path.closeSubpath()
                }
                operands.removeAll(keepingCapacity: true)

            case "m", "l":
                if operands.count >= 2,
                   let x = operands[operands.count - 2].number(in: bytes),
                   let y = operands[operands.count - 1].number(in: bytes) {
                    if pendingPathStartByte == nil {
                        pendingPathStartByte = operands[operands.count - 2].range.lowerBound
                    }
                    let pt = CGPoint(x: x, y: y).applying(ctm)
                    expandPendingBounds(with: pt)
                    let path = pendingCGPath ?? { let p = CGMutablePath(); pendingCGPath = p; return p }()
                    if op == "m" || path.isEmpty {
                        path.move(to: pt)
                    } else {
                        path.addLine(to: pt)
                    }
                }
                pendingPathRect = nil
                operands.removeAll(keepingCapacity: true)

            case "c":
                if operands.count >= 6,
                   let x1 = operands[operands.count - 6].number(in: bytes),
                   let y1 = operands[operands.count - 5].number(in: bytes),
                   let x2 = operands[operands.count - 4].number(in: bytes),
                   let y2 = operands[operands.count - 3].number(in: bytes),
                   let x3 = operands[operands.count - 2].number(in: bytes),
                   let y3 = operands[operands.count - 1].number(in: bytes) {
                    if pendingPathStartByte == nil {
                        pendingPathStartByte = operands[operands.count - 6].range.lowerBound
                    }
                    let p1 = CGPoint(x: x1, y: y1).applying(ctm)
                    let p2 = CGPoint(x: x2, y: y2).applying(ctm)
                    let p3 = CGPoint(x: x3, y: y3).applying(ctm)
                    expandPendingBounds(with: p1)
                    expandPendingBounds(with: p2)
                    expandPendingBounds(with: p3)
                    let path = pendingCGPath ?? { let p = CGMutablePath(); pendingCGPath = p; return p }()
                    if path.isEmpty { path.move(to: p1) }
                    path.addCurve(to: p3, control1: p1, control2: p2)
                    pendingPathCurveCount += 1
                }
                pendingPathRect = nil
                operands.removeAll(keepingCapacity: true)

            case "v", "y":
                if operands.count >= 4,
                   let xa = operands[operands.count - 4].number(in: bytes),
                   let ya = operands[operands.count - 3].number(in: bytes),
                   let xb = operands[operands.count - 2].number(in: bytes),
                   let yb = operands[operands.count - 1].number(in: bytes) {
                    if pendingPathStartByte == nil {
                        pendingPathStartByte = operands[operands.count - 4].range.lowerBound
                    }
                    let pA = CGPoint(x: xa, y: ya).applying(ctm)
                    let pB = CGPoint(x: xb, y: yb).applying(ctm)
                    expandPendingBounds(with: pA)
                    expandPendingBounds(with: pB)
                    let path = pendingCGPath ?? { let p = CGMutablePath(); pendingCGPath = p; return p }()
                    let cur = path.isEmpty ? pA : path.currentPoint
                    if path.isEmpty { path.move(to: cur) }
                    if op == "v" {
                        path.addCurve(to: pB, control1: cur, control2: pA)
                    } else {
                        path.addCurve(to: pB, control1: pA, control2: pB)
                    }
                    pendingPathCurveCount += 1
                }
                pendingPathRect = nil
                operands.removeAll(keepingCapacity: true)

            case "h":
                if pendingPathStartByte == nil {
                    pendingPathStartByte = tok.range.lowerBound
                }
                pendingCGPath?.closeSubpath()
                operands.removeAll(keepingCapacity: true)

            case "W", "W*":
                // All subpaths, including an even-odd hole, contribute to the clip.
                let candClip = pendingPathBounds?.standardized
                if let candClip {
                    activeClipRect = activeClipRect.isNull ? candClip : activeClipRect.intersection(candClip)
                    if let cgClipCopy = pendingCGPath?.copy() {
                        activeClipPaths.append(ClipPathEntry(
                            path: cgClipCopy,
                            isEvenOdd: op == "W*",
                            qDepth: stack.count
                        ))
                    }
                    if !stack.isEmpty {
                        stack[stack.count - 1].introducedClip = true
                        stack[stack.count - 1].clipRect = activeClipRect
                    }
                }
                operands.removeAll(keepingCapacity: true)

            case "n":
                clearPendingPath()
                operands.removeAll(keepingCapacity: true)

            case "f", "F", "f*", "S", "s", "B", "B*", "b", "b*":
                if !seenTextOrXObject,
                   (op == "f" || op == "F" || op == "f*"),
                   pendingPathRect != nil,
                   pendingPathCurveCount == 0,
                   let bgRect = pendingPathRect?.applying(ctm).standardized ?? pendingPathBounds?.standardized,
                   bgRect.width >= 350, bgRect.height >= 200 {
                    if stack.isEmpty {
                        backgroundEndByte = max(backgroundEndByte, tok.range.upperBound)
                    } else if stack.count == 1 && stack[0].drawCount == 0 {
                        stack[0].isBackgroundFillOnly = true
                    }
                }
                if let startByte = pendingPathStartByte,
                   var vRect = pendingPathBounds?.standardized,
                   vRect.width > 0.25 || vRect.height > 0.25 {
                    if !activeClipRect.isNull {
                        vRect = vRect.intersection(activeClipRect)
                    }
                    if !vRect.isNull && (vRect.width > 0.25 || vRect.height > 0.25) {
                        let vIdx = vectorSpans.count
                        let stateStr = "\(currentFillCmd) \(currentStrokeCmd) \(currentLineWidthCmd)\n"
                        vectorSpans.append(VectorSpan(
                            byteRange: startByte..<tok.range.upperBound,
                            rect: vRect,
                            enclosingSingleDrawSpan: nil,
                            escapeEndByte: nil,
                            escapeOuterCTM: .identity,
                            activeClipRect: activeClipRect,
                            activeClipPaths: activeClipPaths,
                            prefixStateOps: Data(stateStr.utf8)
                        ))
                        for i in stack.indices {
                            stack[i].descendantVectorIndices.append(vIdx)
                            stack[i].drawCount += 1
                            stack[i].hasOtherNonCTMOps = true
                        }
                    } else {
                        for i in stack.indices {
                            stack[i].drawCount += 1
                            stack[i].hasOtherNonCTMOps = true
                        }
                    }
                } else {
                    for i in stack.indices {
                        stack[i].drawCount += 1
                        stack[i].hasOtherNonCTMOps = true
                    }
                }
                clearPendingPath()
                operands.removeAll(keepingCapacity: true)

            case "Do":
                seenTextOrXObject = true
                if let nameTok = operands.last, nameTok.kind == .name, var xName = nameTok.string(in: bytes) {
                    if xName.hasPrefix("/") { xName.removeFirst() }
                    let baseInfo = formInfos[xName]
                    let formMat = baseInfo?.matrix ?? .identity
                    let effectiveCTM = formMat.concatenating(ctm)
                    let baseRect = baseInfo?.bbox ?? CGRect(x: 0, y: 0, width: 1, height: 1)
                    let drawnRect = baseRect.applying(effectiveCTM).standardized
                    let clippedRect = activeClipRect.isNull ? drawnRect : drawnRect.intersection(activeClipRect)
                    let occIndex = doOccurrences.count

                    for i in stack.indices {
                        stack[i].drawCount += 1
                        if i == stack.count - 1 {
                            stack[i].directDoTokenIndices.append(occIndex)
                            if stack[i].drawCount > 1 { stack[i].hasOtherNonCTMOps = true }
                        } else {
                            stack[i].hasOtherNonCTMOps = true
                        }
                        stack[i].descendantDoTokenIndices.append(occIndex)
                    }

                    doOccurrences.append(MatchedDoOp(
                        tokenIndex: occIndex,
                        drawOrder: drawOrderCounter,
                        name: xName,
                        xobjectNameRange: nameTok.range,
                        doEnd: tok.range.upperBound,
                        ctmAtDo: effectiveCTM,
                        baseCTMWithoutFormMatrix: ctm,
                        drawnRect: drawnRect,
                        visibleClippedRect: clippedRect.isNull ? drawnRect : clippedRect,
                        activeClipRect: activeClipRect,
                        activeClipPaths: activeClipPaths.map { ($0.path, $0.isEvenOdd) },
                        allClipEntries: activeClipPaths,
                        flatNoClipSpan: nil,
                        flatNoClipOuterCTM: .identity,
                        tightClipQSpan: nil,
                        tightClipOuterCTM: .identity,
                        escapeQEnd: nil,
                        escapeOuterCTM: .identity
                    ))
                    drawOrderCounter += 1
                }
                operands.removeAll(keepingCapacity: true)

            case "BDC", "BMC":
                markedContentDepth += 1
                if trackTextOps, activeEIUnicodeRunDepth == nil {
                    let tagTok = (op == "BDC" && operands.count >= 2) ? operands[operands.count - 2] : operands.last
                    if let tagStr = tagTok?.string(in: bytes), tagStr == "/EIUnicodeRun" {
                        activeEIUnicodeRunDepth = markedContentDepth
                        if let lastFrame = stack.last, lastFrame.drawCount == 0 {
                            activeEIUnicodeStartByte = lastFrame.qTokenStart
                            activeEIUnicodeStartStackCount = stack.count - 1
                        } else {
                            activeEIUnicodeStartByte = tagTok?.range.lowerBound ?? tok.range.lowerBound
                            activeEIUnicodeStartStackCount = -1
                        }
                        activeEIUnicodeInnerOp = nil
                    }
                }
                operands.removeAll(keepingCapacity: true)

            case "EMC":
                if let activeDepth = activeEIUnicodeRunDepth, markedContentDepth == activeDepth {
                    if let startByte = activeEIUnicodeStartByte, let inner = activeEIUnicodeInnerOp {
                        if activeEIUnicodeStartStackCount >= 0 {
                            pendingCloseEIUnicodeQ = (activeEIUnicodeStartStackCount, startByte, inner)
                        } else {
                            matchedTextOps.append(MatchedTextOp(
                                op: inner.op,
                                byteRange: startByte..<tok.range.upperBound,
                                replacementIfRemoved: Data(" ".utf8),
                                trm: inner.trm,
                                fontSize: inner.fontSize,
                                horizScale: inner.horizScale,
                                charSpace: inner.charSpace,
                                wordSpace: inner.wordSpace,
                                metrics: inner.metrics,
                                operandTok: inner.operandTok,
                                startPagePt: inner.startPagePt,
                                endPagePt: inner.endPagePt,
                                midGlyphY: inner.midGlyphY,
                                baselineY: inner.baselineY,
                                effHeight: inner.effHeight,
                                advanceTextSpace: inner.advanceTextSpace,
                                renderingMode: 0,
                                btBlockID: -1,
                                repositionedBeforeThisOp: true,
                                isEIUnicodeRunBlock: true
                            ))
                        }
                    }
                    activeEIUnicodeRunDepth = nil
                    activeEIUnicodeStartByte = nil
                    activeEIUnicodeInnerOp = nil
                }
                markedContentDepth = max(0, markedContentDepth - 1)
                operands.removeAll(keepingCapacity: true)

            case "BT":
                seenTextOrXObject = true
                if trackTextOps {
                    btBlockID += 1
                    repositionedSinceLastTextOp = true
                    textMatrix = .identity
                    lineMatrix = .identity
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "ET":
                if trackTextOps {
                    repositionedSinceLastTextOp = true
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tr":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.renderingMode = Int(v.rounded())
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tf":
                if trackTextOps, operands.count >= 2,
                   let size = operands[operands.count - 1].number(in: bytes),
                   var fName = operands[operands.count - 2].string(in: bytes) {
                    if fName.hasPrefix("/") { fName.removeFirst() }
                    textState.fontName = fName
                    textState.fontSize = size
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "TL":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.leading = v
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tc":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.charSpace = v
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tw":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.wordSpace = v
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tz":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.horizScale = v / 100.0
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Ts":
                if trackTextOps, let v = operands.last?.number(in: bytes) {
                    textState.textRise = v
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Tm":
                if trackTextOps, operands.count >= 6,
                   let a = operands[operands.count - 6].number(in: bytes),
                   let b = operands[operands.count - 5].number(in: bytes),
                   let c = operands[operands.count - 4].number(in: bytes),
                   let d = operands[operands.count - 3].number(in: bytes),
                   let e = operands[operands.count - 2].number(in: bytes),
                   let f = operands[operands.count - 1].number(in: bytes) {
                    lineMatrix = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                    textMatrix = lineMatrix
                    repositionedSinceLastTextOp = true
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "Td":
                if trackTextOps, operands.count >= 2,
                   let tx = operands[operands.count - 2].number(in: bytes),
                   let ty = operands[operands.count - 1].number(in: bytes) {
                    lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix)
                    textMatrix = lineMatrix
                    repositionedSinceLastTextOp = true
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "TD":
                if trackTextOps, operands.count >= 2,
                   let tx = operands[operands.count - 2].number(in: bytes),
                   let ty = operands[operands.count - 1].number(in: bytes) {
                    textState.leading = -ty
                    lineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(lineMatrix)
                    textMatrix = lineMatrix
                    repositionedSinceLastTextOp = true
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "T*":
                if trackTextOps {
                    lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                    textMatrix = lineMatrix
                    repositionedSinceLastTextOp = true
                }
                for i in stack.indices { stack[i].hasOtherNonCTMOps = true }
                operands.removeAll(keepingCapacity: true)

            case "sh":
                for i in stack.indices {
                    stack[i].drawCount += 1
                    stack[i].hasOtherNonCTMOps = true
                }
                operands.removeAll(keepingCapacity: true)

            case "Tj", "TJ", "'", "\"":
                for i in stack.indices {
                    stack[i].drawCount += 1
                    stack[i].hasOtherNonCTMOps = true
                }
                if trackTextOps, let mainOperand = operands.last {
                    var startByte = mainOperand.range.lowerBound
                    var removalReplacement = Data(" ".utf8)
                    var repositionedHere = repositionedSinceLastTextOp
                    if op == "'" {
                        lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                        textMatrix = lineMatrix
                        removalReplacement = Data(" T* ".utf8)
                        repositionedHere = true
                    } else if op == "\"", operands.count >= 3 {
                        let awTok = operands[operands.count - 3]
                        let acTok = operands[operands.count - 2]
                        startByte = awTok.range.lowerBound
                        if let aw = awTok.number(in: bytes), let ac = acTok.number(in: bytes) {
                            textState.wordSpace = aw
                            textState.charSpace = ac
                            let awStr = awTok.string(in: bytes) ?? "0"
                            let acStr = acTok.string(in: bytes) ?? "0"
                            removalReplacement = Data(" \(awStr) Tw \(acStr) Tc T* ".utf8)
                        } else {
                            removalReplacement = Data(" T* ".utf8)
                        }
                        lineMatrix = CGAffineTransform(translationX: 0, y: -textState.leading).concatenating(lineMatrix)
                        textMatrix = lineMatrix
                        repositionedHere = true
                    }

                    let effFS = abs(textState.fontSize) > 1e-4 ? textState.fontSize : 12.0
                    let tfs = CGAffineTransform(
                        a: effFS * textState.horizScale,
                        b: 0,
                        c: 0,
                        d: effFS,
                        tx: 0,
                        ty: textState.textRise
                    )
                    let trm = tfs.concatenating(textMatrix).concatenating(ctm)
                    let fMetrics = fontMetrics[textState.fontName]
                    let advanceTextSpace: CGFloat
                    if op == "TJ", mainOperand.kind == .array {
                        advanceTextSpace = estimateTJAdvanceInTextSpace(
                            arrayTok: mainOperand,
                            in: bytes,
                            metrics: fMetrics,
                            fontSize: effFS,
                            horizScale: textState.horizScale,
                            charSpace: textState.charSpace,
                            wordSpace: textState.wordSpace
                        )
                    } else {
                        advanceTextSpace = estimateStringAdvanceInTextSpace(
                            token: mainOperand,
                            in: bytes,
                            metrics: fMetrics,
                            fontSize: effFS,
                            horizScale: textState.horizScale,
                            charSpace: textState.charSpace,
                            wordSpace: textState.wordSpace
                        )
                    }

                    let startPagePt = CGPoint(x: 0, y: 0).applying(trm)
                    let endTextPt = CGPoint(x: advanceTextSpace, y: textState.textRise)
                        .applying(textMatrix)
                        .applying(ctm)
                    let midGlyphY = CGPoint(x: 0, y: 0.35).applying(trm).y
                    let effHeight = max(4.0, hypot(trm.c, trm.d))

                    let recorded = MatchedTextOp(
                        op: op,
                        byteRange: startByte..<tok.range.upperBound,
                        replacementIfRemoved: removalReplacement,
                        trm: trm,
                        fontSize: effFS,
                        horizScale: textState.horizScale,
                        charSpace: textState.charSpace,
                        wordSpace: textState.wordSpace,
                        metrics: fMetrics,
                        operandTok: mainOperand,
                        startPagePt: startPagePt,
                        endPagePt: endTextPt,
                        midGlyphY: midGlyphY,
                        baselineY: startPagePt.y,
                        effHeight: effHeight,
                        advanceTextSpace: advanceTextSpace,
                        renderingMode: textState.renderingMode,
                        btBlockID: btBlockID,
                        repositionedBeforeThisOp: repositionedHere,
                        isEIUnicodeRunBlock: false
                    )

                    if activeEIUnicodeRunDepth != nil {
                        if activeEIUnicodeInnerOp == nil {
                            activeEIUnicodeInnerOp = recorded
                        } else {
                            // A marked line can span several visual font runs.
                            activeEIUnicodeInnerOp?.endPagePt = recorded.endPagePt
                        }
                    } else {
                        matchedTextOps.append(recorded)
                    }

                    if abs(advanceTextSpace) > 1e-4 {
                        textMatrix = CGAffineTransform(translationX: advanceTextSpace, y: 0).concatenating(textMatrix)
                    }
                    repositionedSinceLastTextOp = false
                }
                operands.removeAll(keepingCapacity: true)

            default:
                if numOpsNeededForColor.contains(op), let firstTok = operands.first {
                    let cmdSlice = String(bytes: bytes[firstTok.range.lowerBound..<tok.range.upperBound], encoding: .isoLatin1) ?? ""
                    if op == "rg" || op == "g" || op == "k" || op == "sc" || op == "scn" {
                        currentFillCmd = cmdSlice
                    } else if op == "RG" || op == "G" || op == "K" || op == "SC" || op == "SCN" {
                        currentStrokeCmd = cmdSlice
                    } else if op == "w" {
                        currentLineWidthCmd = cmdSlice
                    }
                } else if !["ri", "gs", "cs", "CS", "i", "M", "d", "j", "J"].contains(op) {
                    for i in stack.indices {
                        stack[i].hasOtherNonCTMOps = true
                    }
                }
                operands.removeAll(keepingCapacity: true)
            }
        }

        // Resolve frame chains per Do (closedFramesForDo[occIndex] is ordered innermost -> outermost)
        for i in doOccurrences.indices {
            let frames = closedFramesForDo[i] ?? []
            let occ = doOccurrences[i]

            var flatSpan: Range<Int>? = nil
            var flatOuter = occ.baseCTMWithoutFormMatrix
            var tightSpan: Range<Int>? = nil
            var tightOuter = CGAffineTransform.identity
            var tightDepth: Int? = nil

            for frame in frames {
                guard frame.drawCount == 1 else { break }
                let isBalancedBDC = (frame.markedContentDepthAtOpen == frame.markedContentDepthAtClose)
                if frame.introducedClip {
                    let trimmedRatio = (occ.drawnRect.width * occ.drawnRect.height > 0)
                        ? ((occ.drawnRect.width * occ.drawnRect.height) - (occ.visibleClippedRect.width * occ.visibleClippedRect.height))
                        : 0
                    // A triangle, round crop or cutout can have the full image's
                    // bounding box. Move its one-draw clip with the image, too.
                    let hasShapedCrop = occ.allClipEntries.contains { entry in
                        entry.qDepth == frame.qDepth + 1 && !entry.path.isRect(nil)
                            && entry.path.boundingBox.intersects(occ.drawnRect)
                    }
                    if tightSpan == nil && isBalancedBDC && (trimmedRatio > 8.0 || hasShapedCrop) {
                        tightSpan = frame.qStart..<frame.qEnd
                        tightOuter = frame.outerCTM
                        flatOuter = frame.outerCTM
                        tightDepth = frame.qDepth + 1
                    }
                } else if isBalancedBDC && !frame.hasOtherNonCTMOps {
                    flatSpan = frame.qStart..<frame.qEnd
                    flatOuter = frame.outerCTM
                }
            }

            // Outer multi-object / page-margin clip frame to escape when moving past its clip boundary
            var escapeQEnd: Int? = nil
            var escapeOuter = CGAffineTransform.identity
            for frame in frames.reversed() where frame.introducedClip {
                if let tightSpan, frame.qStart == tightSpan.lowerBound && frame.qEnd == tightSpan.upperBound {
                    continue
                }
                escapeQEnd = frame.qEnd
                escapeOuter = frame.outerCTM
                break
            }

            let outerClipPaths: [(path: CGPath, isEvenOdd: Bool)] = occ.allClipEntries.compactMap { entry in
                if let tightDepth, entry.qDepth >= tightDepth { return nil }
                return (entry.path, entry.isEvenOdd)
            }

            doOccurrences[i].flatNoClipSpan = flatSpan
            doOccurrences[i].flatNoClipOuterCTM = flatOuter
            doOccurrences[i].tightClipQSpan = tightSpan
            doOccurrences[i].tightClipOuterCTM = tightOuter
            doOccurrences[i].escapeQEnd = escapeQEnd
            doOccurrences[i].escapeOuterCTM = escapeOuter
            doOccurrences[i].activeClipPaths = outerClipPaths
        }

        for vIdx in vectorSpans.indices {
            let cands = vectorEscapeCandidates[vIdx] ?? []
            let singleSpan = cands.first(where: { $0.singleSpan != nil })?.singleSpan
            let outerClip = cands.reversed().first(where: { $0.introducedClip })
            vectorSpans[vIdx] = VectorSpan(
                byteRange: vectorSpans[vIdx].byteRange,
                rect: vectorSpans[vIdx].rect,
                enclosingSingleDrawSpan: singleSpan,
                escapeEndByte: outerClip?.qEnd,
                escapeOuterCTM: outerClip?.outerCTM ?? .identity,
                activeClipRect: vectorSpans[vIdx].activeClipRect,
                activeClipPaths: vectorSpans[vIdx].activeClipPaths,
                prefixStateOps: vectorSpans[vIdx].prefixStateOps
            )
        }

        var replacements: [ByteReplacement] = []
        var replacementSeq = 0
        var consumedDoIndices: Set<Int> = []
        var consumedVectorIndices: Set<Int> = []
        var consumedTextOpIndices: Set<Int> = []
        var removedTextOpCount = 0
        var appendTail = Data()
        var extraObjects: [(objNum: Int, body: Data)] = []
        var addedXObjectRefs: [(name: String, objNum: Int)] = []
        var addedFontRefs: [(name: String, objNum: Int)] = []
        var allocatedFonts: [String: String] = [:]

        struct LayeredEmission {
            let zOrder: Int
            let sequence: Int
            let data: Data
        }
        var behindOps: [LayeredEmission] = []
        var frontOps: [LayeredEmission] = []
        var layerSeq = 0

        func layerTag(for placement: PDFElementLayerPlacement) -> String {
            switch placement {
            case .behindContent: return "behind"
            case .inFrontOfContent: return "front"
            case .auto: return "auto"
            }
        }

        func wrapFigureBDC(_ inner: Data, placement: PDFElementLayerPlacement) -> Data {
            var out = Data("\n/EIFigure << /EILayer (\(layerTag(for: placement))) >> BDC\n".utf8)
            out.append(inner)
            out.append(Data("\nEMC\n".utf8))
            return out
        }

        struct PendingFormPatch {
            let occ: MatchedDoOp
            let formInfo: FormXObjectInfo
            var subPlan: PageEditPlan = PageEditPlan()
            var liftedImages: [(cgImage: CGImage, rect: CGRect, layerPlacement: PDFElementLayerPlacement, zOrder: Int)] = []
            /// Indices into `plan.textEdits` whose native text removal is delegated into this Form XObject.
            var textEditIndices: [Int] = []
        }
        var pendingFormPatches: [Int: PendingFormPatch] = [:]

        func queueFormPatch(for occ: MatchedDoOp, formInfo: FormXObjectInfo, mutate: (inout PendingFormPatch) -> Void) {
            var entry = pendingFormPatches[occ.tokenIndex] ?? PendingFormPatch(occ: occ, formInfo: formInfo)
            mutate(&entry)
            pendingFormPatches[occ.tokenIndex] = entry
        }

        // Form resource names are scoped to the parent stream, and a single
        // resource can be painted several times. Select the invocation covering
        // the target child rather than patching the first use of that name.
        func formInvocation(named name: String, containing target: CGRect) -> MatchedDoOp? {
            let targetArea = max(1, target.width * target.height)
            var best: MatchedDoOp?
            var bestOverlap: CGFloat = 0
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for occ in doOccurrences where occ.name == name {
                let matrix = occ.ctmAtDo
                guard abs(matrix.a * matrix.d - matrix.b * matrix.c) > 1e-8 else { continue }
                let bounds = occ.visibleClippedRect
                let overlap = bounds.intersection(target)
                guard !overlap.isNull else { continue }
                let fraction = overlap.width * overlap.height / targetArea
                let distance = hypot(bounds.midX - target.midX, bounds.midY - target.midY)
                guard fraction > 0.5 else { continue }
                if fraction > bestOverlap || (fraction == bestOverlap && distance < bestDistance) {
                    best = occ
                    bestOverlap = fraction
                    bestDistance = distance
                }
            }
            return best
        }

        func claimMatches(
            targetRect: CGRect,
            imageName: String?,
            sliceNames: [String]?,
            sliceRects: [CGRect]?,
            preferredDrawOrder: Int?
        ) -> [MatchedDoOp] {
            var claimed: [MatchedDoOp] = []
            if let slices = sliceNames, slices.count > 1 {
                for (sIdx, sName) in slices.enumerated() {
                    let expected = (sliceRects != nil && sIdx < sliceRects!.count) ? sliceRects![sIdx] : targetRect
                    if let match = bestUnclaimedDo(name: sName, targetRect: expected, preferredDrawOrder: nil, in: doOccurrences, excluding: consumedDoIndices) {
                        consumedDoIndices.insert(match.tokenIndex)
                        claimed.append(match)
                    }
                }
                return claimed
            }
            if let match = bestUnclaimedDo(name: imageName, targetRect: targetRect, preferredDrawOrder: preferredDrawOrder, in: doOccurrences, excluding: consumedDoIndices) {
                consumedDoIndices.insert(match.tokenIndex)
                claimed.append(match)
            }
            return claimed
        }

        func claimPairedShadows(names: [String]?, rects: [CGRect]?) -> [MatchedDoOp] {
            guard let names, !names.isEmpty else { return [] }
            var shadows: [MatchedDoOp] = []
            for (idx, sName) in names.enumerated() {
                let sRect = (rects != nil && idx < rects!.count) ? rects![idx] : .zero
                if let match = bestUnclaimedDo(name: sName, targetRect: sRect, preferredDrawOrder: nil, in: doOccurrences, excluding: consumedDoIndices) {
                    consumedDoIndices.insert(match.tokenIndex)
                    shadows.append(match)
                }
            }
            return shadows
        }

        func innerRemovalSpan(for occ: MatchedDoOp) -> Range<Int> {
            if let tight = occ.tightClipQSpan {
                return tight
            }
            if let flat = occ.flatNoClipSpan {
                return flat
            }
            return occ.xobjectNameRange.lowerBound..<occ.doEnd
        }

        func buildRelocatedData(for occ: MatchedDoOp, delta: CGAffineTransform, inOuterCTM outerCTM: CGAffineTransform) -> Data {
            if let tight = occ.tightClipQSpan {
                let localMatrix = outerCTM.concatenating(delta).concatenating(outerCTM.inverted())
                var wrapped = Data("\nq \(formatMatrix(localMatrix)) cm\n".utf8)
                wrapped.append(contentsOf: bytes[tight])
                wrapped.append(Data("\nQ\n".utf8))
                return wrapped
            }
            let targetPageCTM = occ.baseCTMWithoutFormMatrix.concatenating(delta)
            let invOuter = abs(outerCTM.a * outerCTM.d - outerCTM.b * outerCTM.c) > 1e-8 ? outerCTM.inverted() : .identity
            let localCTM = targetPageCTM.concatenating(invOuter)
            return Data("\nq \(formatMatrix(localCTM)) cm /\(occ.name) Do Q\n".utf8)
        }

        func wouldClip(rect: CGRect, against clip: CGRect) -> Bool {
            guard !clip.isNull else { return false }
            let area = max(1.0, rect.width * rect.height)
            let inter = rect.intersection(clip)
            if inter.isNull { return true }
            return (inter.width * inter.height) < area * 0.998
        }

        func claimVectorSpans(inside targetRect: CGRect) -> [VectorSpan] {
            let expanded = targetRect.insetBy(dx: -2.0, dy: -2.0)
            var matched: [VectorSpan] = []
            for (idx, span) in vectorSpans.enumerated() where !consumedVectorIndices.contains(idx) {
                let area = max(1.0, span.rect.width * span.rect.height)
                let inter = span.rect.intersection(expanded)
                guard !inter.isNull, (inter.width * inter.height) / area >= 0.80 else { continue }
                matched.append(span)
                consumedVectorIndices.insert(idx)
            }
            return matched
        }

        func addReplacement(_ range: Range<Int>, _ data: Data) {
            replacements.append(ByteReplacement(range: range, replacement: data, order: replacementSeq))
            replacementSeq += 1
        }

        // 1. Deletes: genuinely delete source XObjects (+ paired shadows), or isolated vector spans.
        for del in plan.deletes {
            let claimed = !del.isVectorGraphic && (del.formPath?.isEmpty ?? true)
                ? claimMatches(targetRect: del.origRect, imageName: del.imageName, sliceNames: del.sliceNames, sliceRects: del.sliceRects, preferredDrawOrder: del.drawIndex)
                : []
            if !claimed.isEmpty {
                let shadows = claimPairedShadows(names: del.pairedShadowNames, rects: del.pairedShadowRects)
                for occ in claimed + shadows {
                    addReplacement(innerRemovalSpan(for: occ), Data(" ".utf8))
                }
            } else if !del.isVectorGraphic,
                      let firstForm = del.formPath?.first,
                      let formInfo = formInfos[firstForm],
                      formRecursionDepth < 3,
                      let invFormCTM = formInvocation(named: firstForm, containing: del.origRect) {
                // Target image resides inside a Form XObject invocation on this page: patch an updated clone of that Form
                let pageToForm = invFormCTM.ctmAtDo.inverted()
                let subDel = MaskRequest(
                    origRect: del.origRect.applying(pageToForm).standardized,
                    imageName: del.imageName,
                    sliceNames: del.sliceNames,
                    sliceRects: del.sliceRects?.map { $0.applying(pageToForm).standardized },
                    pairedShadowNames: del.pairedShadowNames,
                    pairedShadowRects: del.pairedShadowRects?.map { $0.applying(pageToForm).standardized },
                    drawIndex: nil,
                    formPath: Array(del.formPath!.dropFirst()),
                    isVectorGraphic: false,
                    fallbackMaskColor: del.fallbackMaskColor
                )
                queueFormPatch(for: invFormCTM, formInfo: formInfo) { $0.subPlan.deletes.append(subDel) }
            } else if del.isVectorGraphic {
                let vSpans = claimVectorSpans(inside: del.origRect)
                if !vSpans.isEmpty {
                    for vs in vSpans {
                        let spanRange = vs.enclosingSingleDrawSpan ?? vs.byteRange
                        addReplacement(spanRange, Data(" ".utf8))
                    }
                } else {
                    appendMaskRect(del.origRect, color: del.fallbackMaskColor, to: &appendTail)
                }
            }
            // Note: zero appendMaskRect fallback for raster deletes — never bake opaque white boxes over overlapping images.
        }

        // 2. Moves / Resizes: update in place with flattened CTM, or escape enclosing page-margin clip frames cleanly.
        for mv in plan.moves {
            guard mv.origRect.width > 0.5, mv.origRect.height > 0.5 else { continue }
            let delta = transform(from: mv.origRect, to: mv.newRect)
            let claimed = !mv.isVectorGraphic && (mv.formPath?.isEmpty ?? true)
                ? claimMatches(targetRect: mv.origRect, imageName: mv.imageName, sliceNames: mv.sliceNames, sliceRects: mv.sliceRects, preferredDrawOrder: mv.drawIndex)
                : []

            if !claimed.isEmpty {
                let shadows = claimPairedShadows(names: mv.pairedShadowNames, rects: mv.pairedShadowRects)
                let orderedGroup = shadows + claimed // Shadows paint behind primary image
                if mv.layerPlacement != .auto {
                    for occ in orderedGroup {
                        addReplacement(innerRemovalSpan(for: occ), Data(" ".utf8))
                        let emitted = wrapFigureBDC(
                            buildRelocatedData(for: occ, delta: delta, inOuterCTM: .identity),
                            placement: mv.layerPlacement
                        )
                        layerSeq += 1
                        let entry = LayeredEmission(zOrder: mv.zOrder, sequence: layerSeq, data: emitted)
                        if mv.layerPlacement == .behindContent {
                            behindOps.append(entry)
                        } else {
                            frontOps.append(entry)
                        }
                    }
                } else {
                    let needsClipEscape = orderedGroup.contains { occ in
                        wouldClip(rect: mv.newRect, against: occ.activeClipRect)
                            || wouldRectBeClipped(mv.newRect, byClipPaths: occ.activeClipPaths)
                            || wouldClip(rect: occ.drawnRect.applying(delta).standardized, against: occ.activeClipRect)
                            || wouldRectBeClipped(occ.drawnRect.applying(delta).standardized, byClipPaths: occ.activeClipPaths)
                    }

                    if needsClipEscape, let escapeEnd = claimed.first?.escapeQEnd ?? orderedGroup.compactMap(\.escapeQEnd).first {
                        let escapeOuter = claimed.first?.escapeOuterCTM ?? .identity
                        for occ in orderedGroup {
                            addReplacement(innerRemovalSpan(for: occ), Data(" ".utf8))
                            let emitted = buildRelocatedData(for: occ, delta: delta, inOuterCTM: escapeOuter)
                            addReplacement(escapeEnd..<escapeEnd, emitted)
                        }
                    } else {
                        for occ in orderedGroup {
                            let targetSpan = innerRemovalSpan(for: occ)
                            let outerCTM = (occ.tightClipQSpan != nil) ? occ.tightClipOuterCTM : occ.flatNoClipOuterCTM
                            let replaced = buildRelocatedData(for: occ, delta: delta, inOuterCTM: outerCTM)
                            addReplacement(targetSpan, replaced)
                        }
                    }
                }
            } else if !mv.isVectorGraphic,
                      let firstForm = mv.formPath?.first,
                      let formInfo = formInfos[firstForm],
                      formRecursionDepth < 3,
                      let invFormCTM = formInvocation(named: firstForm, containing: mv.origRect) {
                let formBoundsPage = formInfo.bbox.applying(invFormCTM.ctmAtDo).standardized
                let mustLiftForLayer = (mv.layerPlacement != .auto) && (mv.fallbackCGImage != nil)
                let fitsInsideForm = !mustLiftForLayer
                    && !wouldClip(rect: mv.newRect, against: formBoundsPage)
                    && invFormCTM.escapeQEnd == nil
                    && !wouldRectBeClipped(mv.newRect, byClipPaths: invFormCTM.activeClipPaths)
                let pageToForm = invFormCTM.ctmAtDo.inverted()
                let subOrig = mv.origRect.applying(pageToForm).standardized
                let subNew = mv.newRect.applying(pageToForm).standardized

                if fitsInsideForm {
                    let subMove = MoveRequest(
                        origRect: subOrig,
                        newRect: subNew,
                        imageName: mv.imageName,
                        sliceNames: mv.sliceNames,
                        sliceRects: mv.sliceRects?.map { $0.applying(pageToForm).standardized },
                        pairedShadowNames: mv.pairedShadowNames,
                        pairedShadowRects: mv.pairedShadowRects?.map { $0.applying(pageToForm).standardized },
                        drawIndex: nil,
                        formPath: Array(mv.formPath!.dropFirst()),
                        isVectorGraphic: false,
                        fallbackCGImage: mv.fallbackCGImage,
                        fallbackMaskColor: mv.fallbackMaskColor,
                        layerPlacement: mv.layerPlacement,
                        zOrder: mv.zOrder
                    )
                    queueFormPatch(for: invFormCTM, formInfo: formInfo) { $0.subPlan.moves.append(subMove) }
                    continue
                }
                // Escaped Form XObject boundary (or Form-wrapped slide inside margin clip): delete from Form & lift into page stream
                let subDel = MaskRequest(
                    origRect: subOrig,
                    imageName: mv.imageName,
                    sliceNames: mv.sliceNames,
                    sliceRects: mv.sliceRects?.map { $0.applying(pageToForm).standardized },
                    pairedShadowNames: mv.pairedShadowNames,
                    pairedShadowRects: mv.pairedShadowRects?.map { $0.applying(pageToForm).standardized },
                    drawIndex: nil,
                    formPath: Array(mv.formPath!.dropFirst()),
                    isVectorGraphic: false,
                    fallbackMaskColor: mv.fallbackMaskColor
                )
                queueFormPatch(for: invFormCTM, formInfo: formInfo) { entry in
                    entry.subPlan.deletes.append(subDel)
                    if let cgImg = mv.fallbackCGImage {
                        entry.liftedImages.append((cgImg, mv.newRect, mv.layerPlacement, mv.zOrder))
                    }
                }
            } else if mv.isVectorGraphic {
                let vSpans = claimVectorSpans(inside: mv.origRect)
                if !vSpans.isEmpty {
                    let delta = transform(from: mv.origRect, to: mv.newRect)
                    let escapeEnd = vSpans.compactMap(\.escapeEndByte).max()
                    let escapeOuter = vSpans.first(where: { $0.escapeEndByte == escapeEnd })?.escapeOuterCTM ?? .identity
                    for vs in vSpans {
                        let spanRange = vs.enclosingSingleDrawSpan ?? vs.byteRange
                        addReplacement(spanRange, Data(" ".utf8))
                        let vsClipPaths = vs.activeClipPaths.map { ($0.path, $0.isEvenOdd) }
                        let clippedByActive = wouldClip(rect: mv.newRect, against: vs.activeClipRect)
                            || wouldRectBeClipped(mv.newRect, byClipPaths: vsClipPaths)
                        let shouldEscape = (mv.layerPlacement == .auto) && (escapeEnd != nil) && clippedByActive
                        let matrix = (mv.layerPlacement == .auto && shouldEscape)
                            ? escapeOuter.concatenating(delta).concatenating(escapeOuter.inverted())
                            : delta
                        var movedBytes = Data("\nq \(formatMatrix(matrix)) cm\n".utf8)
                        if vs.enclosingSingleDrawSpan == nil {
                            movedBytes.append(vs.prefixStateOps)
                        }
                        movedBytes.append(contentsOf: bytes[spanRange])
                        movedBytes.append(Data("\nQ\n".utf8))
                        if mv.layerPlacement == .behindContent {
                            layerSeq += 1
                            behindOps.append(LayeredEmission(
                                zOrder: mv.zOrder,
                                sequence: layerSeq,
                                data: wrapFigureBDC(movedBytes, placement: .behindContent)
                            ))
                        } else if mv.layerPlacement == .inFrontOfContent {
                            layerSeq += 1
                            frontOps.append(LayeredEmission(
                                zOrder: mv.zOrder,
                                sequence: layerSeq,
                                data: wrapFigureBDC(movedBytes, placement: .inFrontOfContent)
                            ))
                        } else if shouldEscape, let esc = escapeEnd {
                            addReplacement(esc..<esc, movedBytes)
                        } else {
                            appendTail.append(movedBytes)
                        }
                    }
                } else {
                    appendMaskRect(mv.origRect, color: mv.fallbackMaskColor, to: &appendTail)
                    if let cgImg = mv.fallbackCGImage {
                        var imgOps = Data()
                        appendInsertedImage(
                            cgImg,
                            in: mv.newRect,
                            layerPlacement: mv.layerPlacement,
                            existingResourceDictData: existingResourceDictData,
                            nextObjNum: &nextObjNum,
                            extraObjects: &extraObjects,
                            addedXObjectRefs: &addedXObjectRefs,
                            to: &imgOps
                        )
                        if mv.layerPlacement == .behindContent {
                            layerSeq += 1
                            behindOps.append(LayeredEmission(zOrder: mv.zOrder, sequence: layerSeq, data: imgOps))
                        } else if mv.layerPlacement == .inFrontOfContent {
                            layerSeq += 1
                            frontOps.append(LayeredEmission(zOrder: mv.zOrder, sequence: layerSeq, data: imgOps))
                        } else {
                            appendTail.append(imgOps)
                        }
                    }
                }
            }
        }

        // 3. Inserts: embed brand new pasted/dropped images incrementally respecting z-order placement
        for ins in plan.inserts {
            var imgOps = Data()
            appendInsertedImage(
                ins.cgImage,
                in: ins.newRect,
                layerPlacement: ins.layerPlacement,
                existingResourceDictData: existingResourceDictData,
                nextObjNum: &nextObjNum,
                extraObjects: &extraObjects,
                addedXObjectRefs: &addedXObjectRefs,
                to: &imgOps
            )
            if ins.layerPlacement == .behindContent {
                layerSeq += 1
                behindOps.append(LayeredEmission(zOrder: ins.zOrder, sequence: layerSeq, data: imgOps))
            } else if ins.layerPlacement == .inFrontOfContent {
                layerSeq += 1
                frontOps.append(LayeredEmission(zOrder: ins.zOrder, sequence: layerSeq, data: imgOps))
            } else {
                appendTail.append(imgOps)
            }
        }

        // Compute whether each text op is immediately followed in the same BT block by another text op
        // without an intervening positioning operator (`Tm`/`Td`/`TD`/`T*`/`'`/`"`), so removing it emits
        // exact `[ -kern ] TJ` advance preservation rather than shifting trailing runs left.
        if matchedTextOps.count > 1 {
            for i in 0..<(matchedTextOps.count - 1) {
                let cur = matchedTextOps[i]
                let nxt = matchedTextOps[i + 1]
                if !cur.isEIUnicodeRunBlock && !nxt.isEIUnicodeRunBlock &&
                    cur.btBlockID == nxt.btBlockID && !nxt.repositionedBeforeThisOp {
                    matchedTextOps[i].hasUnpositionedFollowerInSameBT = true
                }
            }
        }

        // 4. Real PDF Text Edits: surgically strip original text-showing operators in-stream (or inside Form XObjects)
        //    and emit clean transparent native PDF text runs directly into the page content stream.
        var matchedTextEditIndices: Set<Int> = []
        for (editIdx, textEdit) in plan.textEdits.enumerated() {
            guard textEdit.origRect.width > 0.5, textEdit.origRect.height > 0.5 else {
                // Brand-new pure content-stream text (no original text to strip)
                matchedTextEditIndices.insert(editIdx)
                continue
            }
            if textEdit.coversOriginal {
                // Cover & Retype keeps every original operator; the mask hides them.
                matchedTextEditIndices.insert(editIdx)
                continue
            }
            var visibleOpsRemovedForEdit = 0
            for (opIdx, textOp) in matchedTextOps.enumerated() where !consumedTextOpIndices.contains(opIdx) {
                if let replacement = replacementForTextOpIfMatches(textOp, targetRect: textEdit.origRect, in: bytes) {
                    consumedTextOpIndices.insert(opIdx)
                    addReplacement(textOp.byteRange, replacement)
                    // Strip invisible OCR / `3 Tr` ops too so stale search text doesn't linger,
                    // but ONLY count visible ops (`Tr != 3`) or `/EIUnicodeRun` blocks toward suppressing the scanned-PDF fallback mask!
                    if textOp.renderingMode != 3 || textOp.isEIUnicodeRunBlock {
                        visibleOpsRemovedForEdit += 1
                        removedTextOpCount += 1
                    }
                }
            }
            if visibleOpsRemovedForEdit > 0 {
                matchedTextEditIndices.insert(editIdx)
            } else if formRecursionDepth < 3 {
                // Check Form XObjects whose bounding rect intersects `textEdit.origRect`
                for occ in doOccurrences where !consumedDoIndices.contains(occ.tokenIndex) {
                    guard let fInfo = formInfos[occ.name] else { continue }
                    let det = occ.ctmAtDo.a * occ.ctmAtDo.d - occ.ctmAtDo.b * occ.ctmAtDo.c
                    guard abs(det) > 1e-8 else { continue }
                    guard occ.visibleClippedRect.insetBy(dx: -3.0, dy: -3.0).intersects(textEdit.origRect) else { continue }
                    let pageToForm = occ.ctmAtDo.inverted()
                    let subRect = textEdit.origRect.applying(pageToForm).standardized
                    let subEdit = TextEditRequest(
                        origRect: subRect,
                        replacementRuns: [],
                        fallbackMaskColor: textEdit.fallbackMaskColor,
                        allowFallbackMask: false
                    )
                    queueFormPatch(for: occ, formInfo: fInfo) { entry in
                        entry.subPlan.textEdits.append(subEdit)
                        entry.textEditIndices.append(editIdx)
                    }
                }
            }
        }

        // 5. Execute combined Form XObject sub-patches once per touched Form occurrence (zero byte-range conflicts!)
        var formVerdictProblemsByEdit: [Int: [TextEditVerdict.Problem]] = [:]
        var formDisturbedElsewhere = 0
        for occIdx in pendingFormPatches.keys.sorted() {
            guard let pending = pendingFormPatches[occIdx] else { continue }
            let hasImageEdits = !pending.subPlan.deletes.isEmpty || !pending.subPlan.moves.isEmpty || !pending.subPlan.inserts.isEmpty
            if let cloned = cloneAndPatchFormXObject(
                formName: pending.occ.name,
                formInfo: pending.formInfo,
                subPlan: pending.subPlan,
                usedNames: Set(formInfos.keys).union(addedXObjectRefs.map(\.name)),
                parentResourcesData: existingResourceDictData,
                requireTextMatchOnly: !hasImageEdits,
                nextObjNum: &nextObjNum,
                extraObjects: &extraObjects,
                addedXObjectRefs: &addedXObjectRefs,
                parser: &parser,
                recursionDepth: formRecursionDepth + 1
            ) {
                addReplacement(pending.occ.xobjectNameRange, Data("/\(cloned.name)".utf8))
                if cloned.removedTextOpCount > 0 {
                    removedTextOpCount += cloned.removedTextOpCount
                    for subIdx in cloned.matchedTextEditIndices where subIdx < pending.textEditIndices.count {
                        matchedTextEditIndices.insert(pending.textEditIndices[subIdx])
                    }
                }
                if let formVerdict = cloned.textEditVerdict {
                    formDisturbedElsewhere += formVerdict.disturbedElsewhere
                    for (subIdx, probs) in formVerdict.problemsByEdit where subIdx < pending.textEditIndices.count {
                        let parentIdx = pending.textEditIndices[subIdx]
                        formVerdictProblemsByEdit[parentIdx, default: []].append(contentsOf: probs)
                    }
                }
                for lifted in pending.liftedImages {
                    var imgOps = Data()
                    appendInsertedImage(
                        lifted.cgImage,
                        in: lifted.rect,
                        layerPlacement: lifted.layerPlacement,
                        existingResourceDictData: existingResourceDictData,
                        nextObjNum: &nextObjNum,
                        extraObjects: &extraObjects,
                        addedXObjectRefs: &addedXObjectRefs,
                        to: &imgOps
                    )
                    if lifted.layerPlacement == .behindContent {
                        layerSeq += 1
                        behindOps.append(LayeredEmission(zOrder: lifted.zOrder, sequence: layerSeq, data: imgOps))
                    } else if lifted.layerPlacement == .inFrontOfContent {
                        layerSeq += 1
                        frontOps.append(LayeredEmission(zOrder: lifted.zOrder, sequence: layerSeq, data: imgOps))
                    } else {
                        appendTail.append(imgOps)
                    }
                }
            }
        }

        // 6. Emit replacement text runs at page top level (with fallback background mask ONLY when 0 native text ops existed, e.g. scanned raster PDF)
        var unicodeFontPool = UnicodeSearchFontPool(
            existingResourcesStr: existingResourceDictData.flatMap { String(data: $0, encoding: .isoLatin1) } ?? ""
        )
        var appendedByEdit: [Int: Data] = [:]
        for (editIdx, textEdit) in plan.textEdits.enumerated() {
            if textEdit.coversOriginal, textEdit.origRect.width > 0.5, textEdit.origRect.height > 0.5 {
                // The caller has already fitted this rect to the line and kept it off any figure.
                appendMaskRect(textEdit.origRect, color: textEdit.fallbackMaskColor, to: &appendTail)
            } else if !matchedTextEditIndices.contains(editIdx),
               textEdit.allowFallbackMask,
               textEdit.origRect.width > 0.5,
               textEdit.origRect.height > 0.5 {
                appendMaskRect(textEdit.origRect.insetBy(dx: -1.5, dy: -1.0), color: textEdit.fallbackMaskColor, to: &appendTail)
            }
            if !textEdit.replacementRuns.isEmpty {
                var editRunsData = Data()
                appendStyledTextRuns(
                    textEdit.replacementRuns,
                    existingResourceDictData: existingResourceDictData,
                    fontMetrics: fontMetrics,
                    justifyToMeasure: textEdit.justifyToMeasure,
                    siblingIndexProvider: { buildSiblingFontIndex(parser: &parser, cacheHandle: cacheHandle) },
                    allocatedFonts: &allocatedFonts,
                    unicodeFontPool: &unicodeFontPool,
                    nextObjNum: &nextObjNum,
                    extraObjects: &extraObjects,
                    addedFontRefs: &addedFontRefs,
                    to: &editRunsData
                )
                appendedByEdit[editIdx] = editRunsData
                appendTail.append(editRunsData)
            }
        }
        unicodeFontPool.finalize(
            nextObjNum: &nextObjNum,
            extraObjects: &extraObjects,
            addedFontRefs: &addedFontRefs
        )

        if !frontOps.isEmpty {
            let orderedFront = frontOps.sorted {
                if $0.zOrder != $1.zOrder { return $0.zOrder < $1.zOrder }
                return $0.sequence < $1.sequence
            }
            for item in orderedFront {
                appendTail.append(item.data)
            }
        }
        if !behindOps.isEmpty {
            let orderedBehind = behindOps.sorted {
                if $0.zOrder != $1.zOrder { return $0.zOrder < $1.zOrder }
                return $0.sequence < $1.sequence
            }
            var behindData = Data("\nq\n".utf8)
            for item in orderedBehind {
                behindData.append(item.data)
            }
            behindData.append(Data("\nQ\n".utf8))
            addReplacement(backgroundEndByte..<backgroundEndByte, behindData)
        }

        let isolateAppend = !appendTail.isEmpty
        if isolateAppend && !strayDepthZeroQTokens.isEmpty {
            for strayQ in strayDepthZeroQTokens {
                addReplacement(strayQ, Data(" ".utf8))
            }
        }

        let sorted = replacements.sorted {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            if $0.range.upperBound != $1.range.upperBound { return $0.range.upperBound < $1.range.upperBound }
            return $0.order < $1.order
        }
        if sorted.count > 1 {
            for i in 1..<sorted.count {
                // Allow multiple zero-length insertions at the same escape offset; reject true byte overlaps
                if sorted[i].range.lowerBound < sorted[i - 1].range.upperBound {
                    return nil
                }
            }
        }

        var output = Data()
        output.reserveCapacity(bytes.count + appendTail.count + 256)
        // Isolate top-level stream state when appending new content so lingering top-level `cm`, `W n`,
        // or unbalanced `q` operators in the original PDF never scale, shift, or clip appended text/images.
        if isolateAppend {
            output.append(Data("q\n".utf8))
        }
        var cursor = 0
        for rep in sorted {
            if rep.range.lowerBound > cursor {
                output.append(contentsOf: bytes[cursor..<rep.range.lowerBound])
            }
            output.append(rep.replacement)
            cursor = rep.range.upperBound
        }
        if cursor < bytes.count {
            output.append(contentsOf: bytes[cursor..<bytes.count])
        }
        // What the original operators read like after the patch, before anything is appended.
        var verdict: TextEditVerdict?
        if trackTextOps {
            var patchedOriginal = Data()
            patchedOriginal.reserveCapacity(bytes.count)
            var at = 0
            for rep in sorted {
                if rep.range.lowerBound > at {
                    patchedOriginal.append(contentsOf: bytes[at..<rep.range.lowerBound])
                }
                patchedOriginal.append(rep.replacement)
                at = rep.range.upperBound
            }
            if at < bytes.count {
                patchedOriginal.append(contentsOf: bytes[at..<bytes.count])
            }
            var computedVerdict = verifyTextEdits(
                plan: plan,
                originalData: streamData,
                originalTokens: tokens,
                patchedData: patchedOriginal,
                appendedByEdit: appendedByEdit,
                addedFontRefs: addedFontRefs,
                extraObjects: extraObjects,
                formInfos: formInfos,
                fonts: fontMetrics,
                parser: &parser
            )
            if formDisturbedElsewhere > 0 {
                computedVerdict.disturbedElsewhere += formDisturbedElsewhere
            }
            for (parentIdx, formProbs) in formVerdictProblemsByEdit {
                computedVerdict.problemsByEdit[parentIdx, default: []].append(contentsOf: formProbs)
            }
            verdict = computedVerdict
        }

        if isolateAppend {
            let closeCount = stack.count + 1
            let closingQs = Array(repeating: "Q", count: closeCount).joined(separator: " ")
            output.append(Data("\n\(closingQs)\n".utf8))
            output.append(appendTail)
        }

        return StreamPatchResult(
            updatedContent: output,
            extraObjects: extraObjects,
            addedXObjectRefs: addedXObjectRefs,
            addedFontRefs: addedFontRefs,
            removedTextOpCount: removedTextOpCount,
            matchedTextEditIndices: matchedTextEditIndices,
            textEditVerdict: verdict
        )
    }

    // MARK: - Checking a Text Edit by Its Result

    /// Reads the page before and after a patch and checks every difference against the requests.
    static func verifyTextEdits(
        plan: PageEditPlan,
        originalData: Data,
        originalTokens: [StreamToken],
        patchedData: Data,
        appendedByEdit: [Int: Data],
        addedFontRefs: [(name: String, objNum: Int)],
        extraObjects: [(objNum: Int, body: Data)],
        formInfos: [String: FormXObjectInfo],
        fonts: [String: PDFFontMetricsInfo],
        parser: inout PDFIncrementalFile
    ) -> TextEditVerdict {
        // Form XObjects are not descended into here: an edit inside one is cloned under a new name
        // and verified directly inside `cloneAndPatchFormXObject` when its stream is patched.
        let before = scanTextFragments(
            contentData: originalData, tokens: originalTokens, formInfos: formInfos, fonts: fonts,
            parser: &parser, targetRect: nil, descendIntoForms: false
        )
        let after = scanTextFragments(
            contentData: patchedData, tokens: tokenizeContentStream(patchedData), formInfos: formInfos,
            fonts: fonts, parser: &parser, targetRect: nil, descendIntoForms: false
        )

        // Include every newly added/aliased font (EISib*, EI_*, EI_Helv*, EI_Uni*) so Check 4b reads
        // back the actual emitted codes and written /Widths rather than falling back to ASCII guesses.
        var postPatchFonts = fonts
        if !addedFontRefs.isEmpty {
            var postParser = parser
            for (objNum, body) in extraObjects {
                postParser.extraObjectBodies[objNum] = body
            }
            let fontEntriesStr = addedFontRefs.map { "/\($0.name) \($0.objNum) 0 R" }.joined(separator: " ")
            let addedResData = Data("<< /Font << \(fontEntriesStr) >> >>".utf8)
            let newlyLoaded = loadFontMetrics(resourcesData: addedResData, parser: &postParser, cacheHandle: nil)
            for (k, v) in newlyLoaded {
                postPatchFonts[k] = v
            }
        }

        // Scan each edit's own appended bytes separately so adjacent columns or multi-line edits
        // never contaminate one another.
        var scannedByEdit: [Int: [ScannedTextFragment]] = [:]
        for (editIdx, editBytes) in appendedByEdit where !editBytes.isEmpty {
            let scan = scanTextFragments(
                contentData: editBytes,
                tokens: tokenizeContentStream(editBytes),
                formInfos: formInfos,
                fonts: postPatchFonts,
                parser: &parser,
                targetRect: nil,
                descendIntoForms: false
            )
            scannedByEdit[editIdx] = scan.visible
        }

        return textEditVerdict(
            plan: plan,
            before: before.visible + before.invisible,
            after: after.visible + after.invisible,
            appendedByEdit: scannedByEdit
        )
    }

    /// The comparison itself, separated from the scanning so it can be reasoned about on its own.
    static func textEditVerdict(
        plan: PageEditPlan,
        before: [ScannedTextFragment],
        after: [ScannedTextFragment],
        appendedByEdit: [Int: [ScannedTextFragment]] = [:]
    ) -> TextEditVerdict {
        var verdict = TextEditVerdict()

        // 1. Pair up what is unchanged. A fragment survives when the same text in the same size
        //    still starts at the same place; everything else either went or moved.
        struct Cell: Hashable { let x: Int; let y: Int }
        func cell(_ p: CGPoint) -> Cell { Cell(x: Int((p.x * 2).rounded(.down)), y: Int((p.y * 2).rounded(.down))) }
        var buckets: [Cell: [Int]] = [:]
        for (index, fragment) in after.enumerated() {
            buckets[cell(fragment.startBaselinePt), default: []].append(index)
        }
        var survivorIndices = Set<Int>()
        var removed: [ScannedTextFragment] = []
        var kept: [ScannedTextFragment] = []
        for fragment in before {
            let home = cell(fragment.startBaselinePt)
            var match: Int?
            search: for dx in -1...1 {
                for dy in -1...1 {
                    for index in buckets[Cell(x: home.x + dx, y: home.y + dy)] ?? []
                    where !survivorIndices.contains(index) {
                        let candidate = after[index]
                        if candidate.text == fragment.text,
                           abs(candidate.fontSize - fragment.fontSize) < 0.05,
                           hypot(candidate.startBaselinePt.x - fragment.startBaselinePt.x,
                                 candidate.startBaselinePt.y - fragment.startBaselinePt.y) < 0.5 {
                            match = index
                            break search
                        }
                    }
                }
            }
            if let match {
                survivorIndices.insert(match)
                kept.append(fragment)
            } else {
                removed.append(fragment)
            }
        }
        // Anything in the patched stream with no counterpart was moved by the patch.
        let moved = after.indices.filter { !survivorIndices.contains($0) }.map { after[$0] }

        func glyphMiddle(_ f: ScannedTextFragment) -> CGPoint {
            CGPoint(
                x: (f.startBaselinePt.x + f.endBaselinePt.x) * 0.5 + f.uCross.x * 0.3 * f.fontSize,
                y: (f.startBaselinePt.y + f.endBaselinePt.y) * 0.5 + f.uCross.y * 0.3 * f.fontSize
            )
        }
        func belongs(_ f: ScannedTextFragment, to rect: CGRect) -> Bool {
            let grown = rect.insetBy(dx: -2, dy: -2)
            if grown.contains(glyphMiddle(f)) { return true }
            let overlap = f.pageRect.intersection(grown)
            guard !overlap.isNull else { return false }
            let area = max(0.01, f.pageRect.width * f.pageRect.height)
            return overlap.width * overlap.height >= 0.3 * area
        }

        let edits = Array(plan.textEdits.enumerated())
        let clearing = edits.filter { $0.element.origRect.width > 0.5 && $0.element.origRect.height > 0.5 }

        // 2. Every removal must be explained by an edit, and every moved fragment is unexplained.
        var removedByEdit: [Int: [ScannedTextFragment]] = [:]
        for fragment in removed {
            if let owner = clearing.first(where: { belongs(fragment, to: $0.element.origRect) }) {
                removedByEdit[owner.offset, default: []].append(fragment)
            } else {
                verdict.disturbedElsewhere += 1
            }
        }
        verdict.disturbedElsewhere += moved.count

        for (index, edit) in edits {
            var problems: [TextEditVerdict.Problem] = []
            let cleared = (removedByEdit[index] ?? []).filter { $0.renderingMode != 3 && $0.renderingMode != 7 }

            // 3. One line means one line. Invisible OCR text is not counted: it is stripped with
            //    the line on purpose and need not share its baseline exactly.
            if !edit.coversOriginal, !cleared.isEmpty {
                let printed = cleared.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                let clusters = lineClusters(of: printed)
                if clusters.count > edit.expectedLineCount {
                    problems.append(.spansSeveralLines(found: clusters.count, expected: edit.expectedLineCount))
                }
                // A slide can paint the same title twice to draw its shadow or heavier face.
                // Flattening the two layers into one editable string would duplicate the text
                // while destroying the effect. Decline before hiding either original layer.
                let layered = clusters.contains { line in
                    var previous: [String: ScannedTextFragment] = [:]
                    for fragment in line {
                        guard let other = previous.updateValue(fragment, forKey: fragment.text) else { continue }
                        let em = min(fragment.fontSize, other.fontSize)
                        let width = hypot(fragment.endBaselinePt.x - fragment.startBaselinePt.x,
                                          fragment.endBaselinePt.y - fragment.startBaselinePt.y)
                        let distance = min(0.22 * em, 0.4 * width)
                        if abs(fragment.fontSize - other.fontSize) < 0.05 * em,
                           hypot(fragment.startBaselinePt.x - other.startBaselinePt.x,
                                 fragment.startBaselinePt.y - other.startBaselinePt.y) <= distance,
                           hypot(fragment.endBaselinePt.x - other.endBaselinePt.x,
                                 fragment.endBaselinePt.y - other.endBaselinePt.y) <= distance {
                            return true
                        }
                    }
                    return false
                }
                if layered { problems.append(.layeredOriginal) }
            }

            let runs = edit.replacementRuns.filter { !$0.text.isEmpty }
            if !runs.isEmpty {
                // The new runs, measured along their own baseline.
                struct Placed { let along: CGFloat; let cross: CGFloat; let size: CGFloat; let count: Int; let u: CGPoint; let v: CGPoint }
                let placed: [Placed] = runs.map { run in
                    let u = CGPoint(x: run.cosAngle, y: run.sinAngle)
                    let v = CGPoint(x: -run.sinAngle, y: run.cosAngle)
                    return Placed(
                        along: run.x * u.x + run.baselineY * u.y,
                        cross: run.x * v.x + run.baselineY * v.y,
                        size: max(1, run.fontSize),
                        count: max(1, run.text.count),
                        u: u, v: v
                    )
                }

                // 4. Runs on one baseline must follow one another. Even the narrowest glyphs take
                //    about a fifth of an em, so a run that starts before the previous one could
                //    have ended means the text is being drawn over itself.
                var overlapping = false
                var rows: [[Placed]] = []
                for p in placed {
                    if let i = rows.firstIndex(where: { abs($0[0].cross - p.cross) <= 0.3 * max($0[0].size, p.size) }) {
                        rows[i].append(p)
                    } else {
                        rows.append([p])
                    }
                }
                for row in rows where row.count > 1 {
                    let ordered = row.sorted { $0.along < $1.along }
                    for (a, b) in zip(ordered, ordered.dropFirst()) {
                        let minimumEnd = a.along + 0.18 * a.size * CGFloat(a.count) - 0.5
                        if b.along < minimumEnd {
                            overlapping = true
                        }
                    }
                }
                if overlapping { problems.append(.overlappingText) }

                // 4b. Read back what was actually written, scoped per-edit AND per-line.
                //
                // Checks 1-4 see only the original operators; the new text is appended after
                // them. Scanning each edit's emitted bytes with post-patch font metrics catches
                // missing glyphs (including 0-glyph total drops) and 0-width /Widths corruption
                // without false-rejecting multi-line edits or same-row table columns.
                let editAppended = appendedByEdit[index] ?? []
                let squashed: (String) -> String = { $0.filter { !$0.isWhitespace } }
                var runRows: [[PDFStyledTextRun]] = []
                for r in runs {
                    let u = CGPoint(x: r.cosAngle, y: r.sinAngle)
                    let v = CGPoint(x: -r.sinAngle, y: r.cosAngle)
                    let rCross = r.x * v.x + r.baselineY * v.y
                    if let rowIdx = runRows.firstIndex(where: { group in
                        guard let ref = group.first else { return false }
                        let rv = CGPoint(x: -ref.sinAngle, y: ref.cosAngle)
                        let refCross = ref.x * rv.x + ref.baselineY * rv.y
                        let sameDir = (ref.cosAngle * u.x + ref.sinAngle * u.y) > 0.995
                        return sameDir && abs(refCross - rCross) <= 0.3 * max(1, max(ref.fontSize, r.fontSize))
                    }) {
                        runRows[rowIdx].append(r)
                    } else {
                        runRows.append([r])
                    }
                }

                var textLostReported = false
                for rowRuns in runRows {
                    let intended = rowRuns.map(\.text).joined()
                    guard !intended.trimmingCharacters(in: .whitespaces).isEmpty,
                          let reference = rowRuns.first else { continue }
                    let u = CGPoint(x: reference.cosAngle, y: reference.sinAngle)
                    let v = CGPoint(x: -reference.sinAngle, y: reference.cosAngle)
                    let lineCross = reference.x * v.x + reference.baselineY * v.y
                    let em = max(1, rowRuns.map(\.fontSize).max() ?? 1)
                    let along: (CGPoint) -> CGFloat = { $0.x * u.x + $0.y * u.y }
                    let cross: (CGPoint) -> CGFloat = { $0.x * v.x + $0.y * v.y }

                    let onThisLine = editAppended
                        .filter { abs(cross($0.lineBaselinePt) - lineCross) <= 0.6 * em }
                        .sorted { along($0.startBaselinePt) < along($1.startBaselinePt) }

                    if onThisLine.isEmpty {
                        if !textLostReported {
                            problems.append(.textLost(expected: intended, written: ""))
                            textLostReported = true
                        }
                    } else {
                        let written = onThisLine.map(\.text).joined()
                        if squashed(written) != squashed(intended), !textLostReported {
                            problems.append(.textLost(expected: intended, written: written))
                            textLostReported = true
                        }
                        let collided = zip(onThisLine, onThisLine.dropFirst()).contains { a, b in
                            along(b.startBaselinePt) < along(a.endBaselinePt) - 0.25 * em
                        }
                        if collided, !problems.contains(.overlappingText) {
                            problems.append(.overlappingText)
                        }
                    }
                }

                // 5. The first line of new text sits where the old line sat.
                if edit.verifyBaseline, !edit.coversOriginal, let first = placed.first {
                    let printed = cleared.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                    if let reference = printed.max(by: { $0.fontSize < $1.fontSize }) {
                        let sameDirection = reference.uAlong.x * first.u.x + reference.uAlong.y * first.u.y > 0.995
                        if sameDirection {
                            let oldCross = reference.lineBaselinePt.x * first.v.x + reference.lineBaselinePt.y * first.v.y
                            let drift = first.cross - oldCross
                            let isIntentionalLeadingNewline = edit.allowsLeadingNewlineShift && drift <= -0.8 * reference.fontSize
                            if !isIntentionalLeadingNewline,
                               abs(drift) > max(0.75, 0.1 * reference.fontSize) {
                                problems.append(.baselineMoved(points: drift))
                            }
                        }
                    }
                }

                // An in-place edit can now wrap into a row below the original rectangle, or
                // expand into a neighbouring column. Compare the actual emitted extents with
                // other visible, parallel text. A deliberate move may still overlap content.
                if edit.verifyBaseline, !edit.coversOriginal, !cleared.isEmpty {
                    let hitsNeighbor = editAppended.contains { addition in
                        guard !addition.text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
                        let u = addition.uAlong
                        let projected: (CGPoint) -> CGFloat = { $0.x * u.x + $0.y * u.y }
                        return kept.contains { old in
                            guard old.renderingMode != 3, old.renderingMode != 7,
                                  old.pageRect.intersects(addition.pageRect),
                                  old.uAlong.x * u.x + old.uAlong.y * u.y > 0.995,
                                  !belongs(old, to: edit.origRect),
                                  !old.text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
                            let dx = old.startBaselinePt.x - addition.startBaselinePt.x
                            let dy = old.startBaselinePt.y - addition.startBaselinePt.y
                            let em = min(old.fontSize, addition.fontSize)
                            guard abs(dy * u.x - dx * u.y) < 0.5 * em else { return false }
                            let right = min(projected(old.endBaselinePt), projected(addition.endBaselinePt))
                            let left = max(projected(old.startBaselinePt), projected(addition.startBaselinePt))
                            return right - left > 0.5
                        }
                    }
                    if hitsNeighbor { problems.append(.coversNeighbor) }
                }

                // 6. Anything left where the new text goes is drawn under it, checked across ALL rows.
                if !edit.coversOriginal, !rows.isEmpty {
                    let coveredAnyRow = rows.contains { row in
                        guard let refP = row.first else { return false }
                        let rowCross = refP.cross
                        let rowMaxSize = row.map(\.size).max() ?? refP.size
                        let stays = kept.filter { fragment in
                            guard fragment.renderingMode != 3, fragment.renderingMode != 7,
                                  belongs(fragment, to: edit.origRect),
                                  !fragment.text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
                            let fCross = fragment.lineBaselinePt.x * refP.v.x + fragment.lineBaselinePt.y * refP.v.y
                            return abs(fCross - rowCross) <= 0.5 * max(fragment.fontSize, rowMaxSize)
                        }
                        guard !stays.isEmpty else { return false }
                        let orderedRow = row.sorted { $0.along < $1.along }
                        var spans: [(CGFloat, CGFloat)] = []
                        for (i, p) in orderedRow.enumerated() {
                            let end = i + 1 < orderedRow.count ? orderedRow[i + 1].along : p.along + 0.5 * p.size * CGFloat(p.count)
                            spans.append((p.along, end))
                        }
                        return stays.contains { fragment in
                            let a0 = fragment.startBaselinePt.x * refP.u.x + fragment.startBaselinePt.y * refP.u.y
                            let a1 = fragment.endBaselinePt.x * refP.u.x + fragment.endBaselinePt.y * refP.u.y
                            let lo = min(a0, a1), hi = max(a0, a1)
                            return spans.contains { min(hi, $0.1) - max(lo, $0.0) > 0.5 }
                        }
                    }
                    if coveredAnyRow { problems.append(.unreadableTextUnderEdit) }
                }
            }

            if !problems.isEmpty { verdict.problemsByEdit[index] = problems }
        }
        return verdict
    }

    static func cloneAndPatchFormXObject(
        formName: String,
        formInfo: FormXObjectInfo,
        subPlan: PageEditPlan,
        usedNames: Set<String>,
        parentResourcesData: Data? = nil,
        requireTextMatchOnly: Bool = false,
        nextObjNum: inout Int,
        extraObjects: inout [(objNum: Int, body: Data)],
        addedXObjectRefs: inout [(name: String, objNum: Int)],
        parser: inout PDFIncrementalFile,
        recursionDepth: Int
    ) -> (name: String, removedTextOpCount: Int, matchedTextEditIndices: Set<Int>, textEditVerdict: TextEditVerdict?)? {
        guard let body = parser.objectBody(objNum: formInfo.objNum),
              let dRange = topLevelDictionaryRange(in: body),
              let dictStr = String(bytes: body[dRange], encoding: .isoLatin1),
              let rawStream = decompressStreamObject(
                body,
                dictStr: dictStr,
                resolvedLength: parser.resolveIntValue(forKey: "Length", in: dictStr),
                resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: dictStr),
                resolvedFilters: parser.resolveFilterNames(in: dictStr)
              ) else {
            return nil
        }
        let formResData = extractResourcesDictionaryData(forPageDict: dictStr, parser: &parser) ?? parentResourcesData
        let nestedForms = loadFormInfos(resourcesData: formResData, parser: &parser)
        var tempNextObj = nextObjNum
        guard let patched = patchContentStream(
            rawStream,
            plan: subPlan,
            formInfos: nestedForms,
            existingResourceDictData: formResData,
            nextObjNum: &tempNextObj,
            parser: &parser,
            formRecursionDepth: recursionDepth
        ) else {
            return nil
        }
        if requireTextMatchOnly && patched.removedTextOpCount == 0 {
            return nil
        }
        nextObjNum = tempNextObj

        extraObjects.append(contentsOf: patched.extraObjects)
        var newFormDict = dictStr
        let formStreamPayload: Data
        if let comp = compressFlate(patched.updatedContent) {
            newFormDict = replaceOrInsertDictEntry(in: newFormDict, key: "Filter", value: "/FlateDecode")
            formStreamPayload = comp
        } else {
            newFormDict = removeDictEntry(in: newFormDict, key: "Filter")
            formStreamPayload = patched.updatedContent
        }
        newFormDict = replaceOrInsertDictEntry(in: newFormDict, key: "Length", value: "\(formStreamPayload.count)")
        newFormDict = removeDictEntry(in: newFormDict, key: "DecodeParms")
        if !patched.addedXObjectRefs.isEmpty || !patched.addedFontRefs.isEmpty {
            var updatedRes = resolveResourcesWithInlineSubdicts(
                resourcesData: formResData,
                includeXObject: !patched.addedXObjectRefs.isEmpty,
                includeFont: !patched.addedFontRefs.isEmpty,
                parser: &parser
            )
            if !patched.addedXObjectRefs.isEmpty {
                updatedRes = mergeSubdictEntries(key: "XObject", intoResourcesStr: updatedRes, entries: patched.addedXObjectRefs)
            }
            if !patched.addedFontRefs.isEmpty {
                updatedRes = mergeSubdictEntries(key: "Font", intoResourcesStr: updatedRes, entries: patched.addedFontRefs)
            }
            let resObjNum = nextObjNum
            nextObjNum += 1
            guard let resourceBytes = updatedRes.data(using: .isoLatin1) else { return nil }
            extraObjects.append((resObjNum, resourceBytes))
            newFormDict = replaceOrInsertDictEntry(in: newFormDict, key: "Resources", value: "\(resObjNum) 0 R")
        }

        let newFormObjNum = nextObjNum
        nextObjNum += 1
        guard var formBody = newFormDict.data(using: .isoLatin1) else { return nil }
        formBody.append(Data("\nstream\n".utf8))
        formBody.append(formStreamPayload)
        formBody.append(Data("\nendstream".utf8))
        extraObjects.append((newFormObjNum, formBody))

        var seq = 1
        var clonedName = "FmMT\(seq)"
        while usedNames.contains(clonedName) {
            seq += 1
            clonedName = "FmMT\(seq)"
        }
        addedXObjectRefs.append((clonedName, newFormObjNum))
        return (clonedName, patched.removedTextOpCount, patched.matchedTextEditIndices, patched.textEditVerdict)
    }

    static func bestUnclaimedDo(
        name: String?,
        targetRect: CGRect,
        preferredDrawOrder: Int? = nil,
        in occurrences: [MatchedDoOp],
        excluding claimed: Set<Int>
    ) -> MatchedDoOp? {
        let targetArea = max(1.0, targetRect.width * targetRect.height)
        var best: MatchedDoOp? = nil
        var bestScore = CGFloat.greatestFiniteMagnitude

        for occ in occurrences where !claimed.contains(occ.tokenIndex) {
            if let name, occ.name != name { continue }
            var maxOverlap: CGFloat = 0
            var minDist = CGFloat.greatestFiniteMagnitude
            for candidateRect in [occ.drawnRect, occ.visibleClippedRect] {
                let inter = candidateRect.intersection(targetRect)
                let interArea = inter.isNull ? 0 : inter.width * inter.height
                let candArea = max(1.0, candidateRect.width * candidateRect.height)
                maxOverlap = max(maxOverlap, interArea / max(targetArea, candArea))
                minDist = min(minDist, hypot(candidateRect.midX - targetRect.midX, candidateRect.midY - targetRect.midY))
            }
            guard maxOverlap >= 0.40 || minDist <= 8.0 else { continue }
            let drawPenalty = preferredDrawOrder.map { CGFloat(abs($0 - occ.drawOrder)) * 0.5 } ?? 0
            let score = minDist + (1.0 - maxOverlap) * 200.0 + drawPenalty
            if score < bestScore {
                bestScore = score
                best = occ
            }
        }
        return best
    }

    static func transform(from src: CGRect, to dst: CGRect) -> CGAffineTransform {
        let sx = dst.width / max(1.0, src.width)
        let sy = dst.height / max(1.0, src.height)
        return CGAffineTransform(translationX: -src.minX, y: -src.minY)
            .concatenating(CGAffineTransform(scaleX: sx, y: sy))
            .concatenating(CGAffineTransform(translationX: dst.minX, y: dst.minY))
    }

    static func formatMatrix(_ m: CGAffineTransform) -> String {
        func f(_ v: CGFloat) -> String {
            let rounded = abs(v) < 1e-6 ? 0.0 : Double(v)
            return String(format: "%.5f", rounded)
                .replacingOccurrences(of: #"(\.\d*?[1-9])0+$"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\.0+$"#, with: "", options: .regularExpression)
        }
        return "\(f(m.a)) \(f(m.b)) \(f(m.c)) \(f(m.d)) \(f(m.tx)) \(f(m.ty))"
    }

    static func appendMaskRect(_ rect: CGRect, color: NSColor, to data: inout Data) {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let r = String(format: "%.4f", Double(srgb.redComponent))
        let g = String(format: "%.4f", Double(srgb.greenComponent))
        let b = String(format: "%.4f", Double(srgb.blueComponent))
        let cmd = "\nq \(r) \(g) \(b) rg \(String(format: "%.3f %.3f %.3f %.3f", rect.minX, rect.minY, rect.width, rect.height)) re f Q\n"
        data.append(Data(cmd.utf8))
    }

    static func appendInsertedImage(
        _ cgImage: CGImage,
        in rect: CGRect,
        layerPlacement: PDFElementLayerPlacement = .auto,
        existingResourceDictData: Data?,
        nextObjNum: inout Int,
        extraObjects: inout [(objNum: Int, body: Data)],
        addedXObjectRefs: inout [(name: String, objNum: Int)],
        to content: inout Data
    ) {
        let existingStr = existingResourceDictData.flatMap { String(data: $0, encoding: .isoLatin1) } ?? ""
        var seq = addedXObjectRefs.count + 1
        var xName = "ImMT\(seq)"
        while existingStr.contains("/\(xName)") || addedXObjectRefs.contains(where: { $0.name == xName }) {
            seq += 1
            xName = "ImMT\(seq)"
        }

        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }

        let imgObjNum = nextObjNum
        nextObjNum += 1

        // 3-tier encoding:
        // Tier 1: Opaque 1-channel monochrome -> lossless 8-bit /DeviceGray /FlateDecode
        let isSourceOpaque: Bool = {
            switch cgImage.alphaInfo {
            case .none, .noneSkipLast, .noneSkipFirst: return true
            default: return false
            }
        }()
        if isSourceOpaque, cgImage.colorSpace?.model == .monochrome {
            var gray = Data(count: w * h)
            let graySpace = CGColorSpaceCreateDeviceGray()
            let drewGray = gray.withUnsafeMutableBytes { gPtr -> Bool in
                guard let gCtx = CGContext(
                    data: gPtr.baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: graySpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                gCtx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            if drewGray {
                let grayPayload: Data
                let grayFilter: String
                if let compGray = compressFlate(gray) {
                    grayPayload = compGray
                    grayFilter = "/Filter /FlateDecode "
                } else {
                    grayPayload = gray
                    grayFilter = ""
                }
                var body = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceGray /BitsPerComponent 8 \(grayFilter)/Length \(grayPayload.count) >>\nstream\n".utf8)
                body.append(grayPayload)
                body.append(Data("\nendstream".utf8))
                extraObjects.append((imgObjNum, body))
                addedXObjectRefs.append((xName, imgObjNum))
                let drawCmd = "\nq \(String(format: "%.4f", rect.width)) 0 0 \(String(format: "%.4f", rect.height)) \(String(format: "%.4f", rect.minX)) \(String(format: "%.4f", rect.minY)) cm /\(xName) Do Q\n"
                content.append(Data(drawCmd.utf8))
                return
            }
        }

        // Standardize into RGBA8 for transparency detection and quantized diagram-vs-photo classification.
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var hasTransparency = false
        for i in stride(from: 3, to: rgba.count, by: 4) {
            if rgba[i] < 254 {
                hasTransparency = true
                break
            }
        }

        if hasTransparency {
            var rgb = Data(count: w * h * 3)
            var alpha = Data(count: w * h)
            rgb.withUnsafeMutableBytes { rgbPtr in
                alpha.withUnsafeMutableBytes { aPtr in
                    let rOut = rgbPtr.bindMemory(to: UInt8.self).baseAddress!
                    let aOut = aPtr.bindMemory(to: UInt8.self).baseAddress!
                    for px in 0..<(w * h) {
                        let s = px * 4
                        let a = rgba[s + 3]
                        aOut[px] = a
                        if a > 0 && a < 255 {
                            let inv = 255.0 / Double(a)
                            rOut[px * 3] = UInt8(min(255, Int((Double(rgba[s]) * inv).rounded())))
                            rOut[px * 3 + 1] = UInt8(min(255, Int((Double(rgba[s + 1]) * inv).rounded())))
                            rOut[px * 3 + 2] = UInt8(min(255, Int((Double(rgba[s + 2]) * inv).rounded())))
                        } else {
                            rOut[px * 3] = rgba[s]
                            rOut[px * 3 + 1] = rgba[s + 1]
                            rOut[px * 3 + 2] = rgba[s + 2]
                        }
                    }
                }
            }

            let smaskObjNum = nextObjNum
            nextObjNum += 1
            let alphaPayload: Data
            let alphaFilter: String
            if let compAlpha = compressFlate(alpha) {
                alphaPayload = compAlpha
                alphaFilter = "/Filter /FlateDecode "
            } else {
                alphaPayload = alpha
                alphaFilter = ""
            }
            var smaskBody = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceGray /BitsPerComponent 8 \(alphaFilter)/Length \(alphaPayload.count) >>\nstream\n".utf8)
            smaskBody.append(alphaPayload)
            smaskBody.append(Data("\nendstream".utf8))
            extraObjects.append((smaskObjNum, smaskBody))

            let rgbPayload: Data
            let rgbFilter: String
            if let compRGB = compressFlate(rgb) {
                rgbPayload = compRGB
                rgbFilter = "/Filter /FlateDecode "
            } else {
                rgbPayload = rgb
                rgbFilter = ""
            }
            var imgBody = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask \(smaskObjNum) 0 R \(rgbFilter)/Length \(rgbPayload.count) >>\nstream\n".utf8)
            imgBody.append(rgbPayload)
            imgBody.append(Data("\nendstream".utf8))
            extraObjects.append((imgObjNum, imgBody))
        } else {
            // Tier 2 vs Tier 3: sample up to 4096 pixels for 15-bit quantized color diversity.
            // Crisp diagrams/charts/screenshots (<= 256 buckets or small rasters <= 65,536 px) stay
            // lossless via /FlateDecode; large continuous-tone photographs use quality-0.95 /DCTDecode.
            let totalPixels = w * h
            let sampleStep = max(1, totalPixels / 4096)
            var buckets = Set<UInt16>()
            buckets.reserveCapacity(260)
            for px in stride(from: 0, to: totalPixels, by: sampleStep) {
                let s = px * 4
                let key = (UInt16(rgba[s] >> 3) << 10)
                    | (UInt16(rgba[s + 1] >> 3) << 5)
                    | UInt16(rgba[s + 2] >> 3)
                buckets.insert(key)
                if buckets.count > 256 { break }
            }

            let useLosslessFlate = buckets.count <= 256 || totalPixels <= 65_536
            if !useLosslessFlate,
               let opaqueCG = ctx.makeImage(),
               let jpegData = encodeJPEG(opaqueCG, quality: 0.95) {
                var body = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length \(jpegData.count) >>\nstream\n".utf8)
                body.append(jpegData)
                body.append(Data("\nendstream".utf8))
                extraObjects.append((imgObjNum, body))
            } else {
                var rgb = Data(count: totalPixels * 3)
                rgb.withUnsafeMutableBytes { rgbPtr in
                    let rOut = rgbPtr.bindMemory(to: UInt8.self).baseAddress!
                    for px in 0..<totalPixels {
                        let s = px * 4
                        rOut[px * 3] = rgba[s]
                        rOut[px * 3 + 1] = rgba[s + 1]
                        rOut[px * 3 + 2] = rgba[s + 2]
                    }
                }
                let rgbPayload: Data
                let rgbFilter: String
                if let compRGB = compressFlate(rgb) {
                    rgbPayload = compRGB
                    rgbFilter = "/Filter /FlateDecode "
                } else {
                    rgbPayload = rgb
                    rgbFilter = ""
                }
                var body = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceRGB /BitsPerComponent 8 \(rgbFilter)/Length \(rgbPayload.count) >>\nstream\n".utf8)
                body.append(rgbPayload)
                body.append(Data("\nendstream".utf8))
                extraObjects.append((imgObjNum, body))
            }
        }

        addedXObjectRefs.append((xName, imgObjNum))
        let layerTag: String
        switch layerPlacement {
        case .behindContent: layerTag = "behind"
        case .inFrontOfContent: layerTag = "front"
        case .auto: layerTag = "auto"
        }
        let drawCmd = "\n/EIFigure << /EILayer (\(layerTag)) >> BDC\nq \(String(format: "%.4f", rect.width)) 0 0 \(String(format: "%.4f", rect.height)) \(String(format: "%.4f", rect.minX)) \(String(format: "%.4f", rect.minY)) cm /\(xName) Do Q\nEMC\n"
        content.append(Data(drawCmd.utf8))
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

}
