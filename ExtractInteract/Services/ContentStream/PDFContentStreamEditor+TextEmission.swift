import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import zlib
import os

nonisolated extension PDFContentStreamEditor {

    // MARK: Lines and columns

    /// Groups fragments into the lines they sit on.
    ///
    /// Two fragments are on one line when they run in the same direction and their baselines,
    /// with any text rise removed, agree to within half the larger font size. Lines in running
    /// text are a full line height apart, and a superscript set with its own `Tm` (as Word does)
    /// sits about a third of an em up, so half an em separates the two cases cleanly.
    ///
    /// Returned in reading order: top to bottom along the cross axis, each line sorted along its
    /// baseline.
    static func lineClusters(of fragments: [ScannedTextFragment]) -> [[ScannedTextFragment]] {
        guard !fragments.isEmpty else { return [] }

        // Direction first: text at different angles is never one line.
        var byDirection: [[ScannedTextFragment]] = []
        for frag in fragments {
            if let index = byDirection.firstIndex(where: { group in
                let u = group[0].uAlong
                return u.x * frag.uAlong.x + u.y * frag.uAlong.y > 0.995
            }) {
                byDirection[index].append(frag)
            } else {
                byDirection.append([frag])
            }
        }

        var lines: [[ScannedTextFragment]] = []
        for group in byDirection {
            let ordered = group.sorted { $0.crossPosition > $1.crossPosition }
            var current: [ScannedTextFragment] = []
            var anchorCross: CGFloat = 0
            var anchorSize: CGFloat = 0
            for frag in ordered {
                if current.isEmpty {
                    current = [frag]
                    anchorCross = frag.crossPosition
                    anchorSize = frag.fontSize
                    continue
                }
                let tolerance = max(1.0, 0.5 * max(anchorSize, frag.fontSize))
                let isSmallSuperOrSubscript: Bool = {
                    let smaller = min(anchorSize, frag.fontSize)
                    let larger = max(anchorSize, frag.fontSize)
                    guard smaller <= larger * 0.78 else { return false }
                    return abs(frag.crossPosition - anchorCross) <= max(1.0, 0.72 * larger)
                }()
                if abs(frag.crossPosition - anchorCross) <= tolerance || isSmallSuperOrSubscript {
                    current.append(frag)
                    // The line's baseline is the one its largest text sits on.
                    if frag.fontSize > anchorSize {
                        anchorSize = frag.fontSize
                        anchorCross = frag.crossPosition
                    }
                } else {
                    lines.append(current)
                    current = [frag]
                    anchorCross = frag.crossPosition
                    anchorSize = frag.fontSize
                }
            }
            if !current.isEmpty { lines.append(current) }
        }
        return lines.map { line in line.sorted { $0.alongPosition < $1.alongPosition } }
    }

    /// Splits a line at gaps too wide to be a space: tab stops and column gutters.
    static func columnSegments(of line: [ScannedTextFragment]) -> [[ScannedTextFragment]] {
        guard line.count > 1 else { return [line] }
        func isPrinted(_ frag: ScannedTextFragment) -> Bool {
            !frag.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        var segments: [[ScannedTextFragment]] = [[line[0]]]
        // The gap is measured from the last fragment that printed something. Word draws the space
        // after a label as a run of its own, so measuring from that space would hide the tab stop
        // behind it.
        var lastPrinted: ScannedTextFragment? = isPrinted(line[0]) ? line[0] : nil
        for frag in line.dropFirst() {
            guard isPrinted(frag) else {
                // Whitespace sits in the gap itself and stays with the text before it.
                segments[segments.count - 1].append(frag)
                continue
            }
            if let previous = lastPrinted {
                let u = previous.uAlong
                let previousEnd = previous.endBaselinePt.x * u.x + previous.endBaselinePt.y * u.y
                let gap = frag.alongPosition - previousEnd
                let size = max(4.0, max(previous.fontSize, frag.fontSize))
                // Inter-word space is about a quarter of an em, and stretched justified spacing
                // rarely reaches one em. A tab to the next stop is usually several.
                if gap > size * 1.5 {
                    segments.append([frag])
                    lastPrinted = frag
                    continue
                }
            }
            segments[segments.count - 1].append(frag)
            lastPrinted = frag
        }
        return segments
    }

    /// The line a point falls on, or the nearest one.
    static func nearestLine(
        in lines: [[ScannedTextFragment]],
        to point: CGPoint
    ) -> [ScannedTextFragment]? {
        var best: [ScannedTextFragment]?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for line in lines {
            guard let first = line.first else { continue }
            let size = line.map(\.fontSize).max() ?? first.fontSize
            let u = first.uAlong
            let v = first.uCross
            let baseline = line.max(by: { $0.fontSize < $1.fontSize })?.crossPosition ?? first.crossPosition
            let pointCross = point.x * v.x + point.y * v.y
            let pointAlong = point.x * u.x + point.y * u.y
            // The band a line's glyphs occupy, from descender to ascender.
            let bandLow = baseline - 0.25 * size
            let bandHigh = baseline + 0.85 * size
            let crossDistance = pointCross < bandLow ? bandLow - pointCross
                : (pointCross > bandHigh ? pointCross - bandHigh : 0)
            let alongMin = line.map(\.alongPosition).min() ?? 0
            let alongMax = line.map { frag in
                frag.endBaselinePt.x * u.x + frag.endBaselinePt.y * u.y
            }.max() ?? alongMin
            let alongDistance = pointAlong < alongMin ? alongMin - pointAlong
                : (pointAlong > alongMax ? pointAlong - alongMax : 0)
            // Being on the line matters far more than being beside its end.
            let score = crossDistance * 10 + alongDistance
            if score < bestScore {
                bestScore = score
                best = line
            }
        }
        return best
    }

    /// The column segment of a line nearest a point along the line.
    static func nearestSegment(
        in segments: [[ScannedTextFragment]],
        to point: CGPoint
    ) -> [ScannedTextFragment] {
        guard segments.count > 1 else { return segments[0] }
        var best = segments[0]
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for segment in segments {
            let printed = segment.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let first = printed.first ?? segment.first else { continue }
            let u = first.uAlong
            let pointAlong = point.x * u.x + point.y * u.y
            let lo = (printed.isEmpty ? segment : printed).map(\.alongPosition).min() ?? 0
            let hi = (printed.isEmpty ? segment : printed).map { frag in
                frag.endBaselinePt.x * u.x + frag.endBaselinePt.y * u.y
            }.max() ?? lo
            let distance = pointAlong < lo ? lo - pointAlong : (pointAlong > hi ? pointAlong - hi : 0)
            if distance < bestDistance {
                bestDistance = distance
                best = segment
            }
        }
        return best
    }

    static func decodePDFStringBytes(token: StreamToken, in bytes: [UInt8]) -> [UInt8] {
        guard token.range.count >= 2 else { return [] }
        let start = token.range.lowerBound
        let end = token.range.upperBound
        let first = bytes[start]
        if first == 40 { // (literal)
            var out: [UInt8] = []
            out.reserveCapacity(token.range.count)
            var i = start + 1
            let limit = end - 1
            while i < limit {
                let b = bytes[i]
                if b == 92 && i + 1 < limit { // backslash escape
                    let next = bytes[i + 1]
                    switch next {
                    case 110: out.append(10); i += 2 // \n
                    case 114: out.append(13); i += 2 // \r
                    case 116: out.append(9);  i += 2 // \t
                    case 98:  out.append(8);  i += 2 // \b
                    case 102: out.append(12); i += 2 // \f
                    case 10:  i += 2                 // line continuation
                    case 13:
                        i += (i + 2 < limit && bytes[i + 2] == 10) ? 3 : 2
                    case 48...55: // octal \ddd
                        var val = Int(next - 48)
                        var len = 1
                        while len < 3 && (i + 1 + len) < limit {
                            let d = bytes[i + 1 + len]
                            if d >= 48 && d <= 55 {
                                val = (val << 3) | Int(d - 48)
                                len += 1
                            } else {
                                break
                            }
                        }
                        out.append(UInt8(val & 0xFF))
                        i += 1 + len
                    default:
                        out.append(next)
                        i += 2
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            return out
        } else if first == 60 { // <hex>
            var nibbles: [UInt8] = []
            nibbles.reserveCapacity(token.range.count)
            var i = start + 1
            let limit = end - 1
            while i < limit {
                let c = bytes[i]
                if c >= 48 && c <= 57 { nibbles.append(c - 48) }
                else if c >= 65 && c <= 70 { nibbles.append(c - 55) }
                else if c >= 97 && c <= 102 { nibbles.append(c - 87) }
                i += 1
            }
            if nibbles.count % 2 == 1 { nibbles.append(0) }
            var out: [UInt8] = []
            out.reserveCapacity(nibbles.count / 2)
            for k in stride(from: 0, to: nibbles.count, by: 2) {
                out.append((nibbles[k] << 4) | nibbles[k + 1])
            }
            return out
        }
        return []
    }

    static func estimateStringAdvanceInTextSpace(
        token: StreamToken,
        in bytes: [UInt8],
        metrics: PDFFontMetricsInfo?,
        fontSize: CGFloat,
        horizScale: CGFloat,
        charSpace: CGFloat,
        wordSpace: CGFloat
    ) -> CGFloat {
        let decoded = decodePDFStringBytes(token: token, in: bytes)
        guard !decoded.isEmpty else { return 0 }

        var looksTwoByte = metrics?.isTwoByteEncoding ?? false
        if metrics == nil && !looksTwoByte && decoded.count >= 4 && decoded.count % 2 == 0 {
            var zeroEven = 0
            for k in stride(from: 0, to: decoded.count, by: 2) where decoded[k] == 0 {
                zeroEven += 1
            }
            if zeroEven * 2 >= decoded.count / 2 {
                looksTwoByte = true
            }
        }

        if looksTwoByte {
            var sum: CGFloat = 0
            for k in stride(from: 0, to: decoded.count - 1, by: 2) {
                let code = (Int(decoded[k]) << 8) | Int(decoded[k + 1])
                let isSpace = (code == 32)
                let wEm = metrics?.widthEm(forCode: code) ?? (isSpace ? 0.28 : 0.52)
                // PDF 32000-1 §9.3.3: Tw applies ONLY to single-byte code 32, never 2-byte codes.
                sum += wEm * fontSize + charSpace
            }
            if sum == 0 && decoded.count >= 2 {
                sum = 0.52 * fontSize + charSpace
            }
            return sum * horizScale
        }

        var sum: CGFloat = 0
        for b in decoded {
            let code = Int(b)
            let isSpace = (b == 32)
            let wEm: CGFloat
            if let metrics {
                wEm = metrics.widthEm(forCode: code, fallbackByte: b)
            } else {
                switch b {
                case 32: wEm = 0.278
                case 105, 108, 116, 102, 114, 73, 49, 46, 44, 58, 59, 33, 124, 39, 106: wEm = 0.28
                case 109, 119, 77, 87, 64, 37: wEm = 0.83
                case 65...90: wEm = 0.67
                default: wEm = 0.556
                }
            }
            sum += wEm * fontSize + charSpace + (isSpace ? wordSpace : 0)
        }
        return sum * horizScale
    }

    static func tokenizeTJArrayInner(arrayTok: StreamToken, in bytes: [UInt8]) -> [StreamToken] {
        guard arrayTok.kind == .array, arrayTok.range.count >= 2 else { return [] }
        let innerStart = arrayTok.range.lowerBound + 1
        let innerEnd = arrayTok.range.upperBound - 1
        guard innerStart < innerEnd else { return [] }
        let innerBytes = Array(bytes[innerStart..<innerEnd])
        let localTokens = tokenizeContentStream(innerBytes)
        return localTokens.map { t in
            StreamToken(kind: t.kind, range: (t.range.lowerBound + innerStart)..<(t.range.upperBound + innerStart))
        }
    }

    static func estimateTJAdvanceInTextSpace(
        arrayTok: StreamToken,
        in bytes: [UInt8],
        metrics: PDFFontMetricsInfo?,
        fontSize: CGFloat,
        horizScale: CGFloat,
        charSpace: CGFloat,
        wordSpace: CGFloat
    ) -> CGFloat {
        let items = tokenizeTJArrayInner(arrayTok: arrayTok, in: bytes)
        var total: CGFloat = 0
        for item in items {
            if item.kind == .literal {
                total += estimateStringAdvanceInTextSpace(
                    token: item,
                    in: bytes,
                    metrics: metrics,
                    fontSize: fontSize,
                    horizScale: horizScale,
                    charSpace: charSpace,
                    wordSpace: wordSpace
                )
            } else if item.kind == .number, let num = item.number(in: bytes) {
                total += (-num / 1000.0) * fontSize * horizScale
            }
        }
        return total
    }

    static func removalReplacementPreservingAdvance(for op: MatchedTextOp) -> Data {
        guard !op.isEIUnicodeRunBlock, op.hasUnpositionedFollowerInSameBT, abs(op.advanceTextSpace) > 1e-3 else {
            return op.replacementIfRemoved
        }
        let rawDenom = op.fontSize * op.horizScale
        let denom = abs(rawDenom) > 1e-4 ? rawDenom : 1.0
        let kerning = -(op.advanceTextSpace / denom) * 1000.0
        guard abs(kerning) > 0.5 else { return op.replacementIfRemoved }
        var out = op.replacementIfRemoved
        out.append(Data(String(format: " [ %.1f ] TJ ", Double(kerning)).utf8))
        return out
    }

    /// Whether this operator's bytes can be read back as text with confidence.
    ///
    /// A run we cannot read, we must not rewrite. Symbol and icon fonts with no meaningful
    /// `/ToUnicode`, and subsets whose codes map to nothing, fall here — and the safe answer is to
    /// leave their bytes exactly where they are rather than guess at a replacement. The threshold
    /// matches the inspector's own notion of reliability so the read and write sides agree.
    static func isTextOpDecodable(_ op: MatchedTextOp, in bytes: [UInt8]) -> Bool {
        guard let metrics = op.metrics, !metrics.ambiguousByteMap else { return false }
        // A font with no /ToUnicode and a symbolic flag carries no recoverable text.
        let isSymbolic = (metrics.traits.flags & (1 << 2)) != 0
        if metrics.toUnicodeMap.isEmpty && isSymbolic { return false }

        // A `TJ` operand is an array mixing strings and numbers; a `Tj` operand is one string.
        var strings: [[UInt8]] = []
        if op.operandTok.kind == .array {
            for element in tokenizeTJArrayInner(arrayTok: op.operandTok, in: bytes)
            where element.kind == .literal {
                strings.append(decodePDFStringBytes(token: element, in: bytes))
            }
        } else {
            strings.append(decodePDFStringBytes(token: op.operandTok, in: bytes))
        }
        strings.removeAll { $0.isEmpty }
        guard !strings.isEmpty else { return false }

        var mapped = 0
        var unmapped = 0
        for chunk in strings {
            let result = metrics.decodeBytesToUnicode(chunk)
            mapped += result.mappedCount
            unmapped += result.unmappedCount
        }
        let total = mapped + unmapped
        guard total > 0 else { return false }
        if metrics.needsUnicodeMap && unmapped > 0 { return false }
        return mapped > 0 && (unmapped == 0 || unmapped * 5 < total)
    }

    static func replacementForTextOpIfMatches(
        _ op: MatchedTextOp,
        targetRect: CGRect,
        in bytes: [UInt8]
    ) -> Data? {
        // Preserve anything we cannot read: its bytes stay untouched at their original position.
        guard isTextOpDecodable(op, in: bytes) else { return nil }

        // Compute oriented 2D axes directly from `op.trm` (works for 0°, 90°, 180°, 270°, and flipped CTMs!)
        let aLen = hypot(op.trm.a, op.trm.b)
        let cLen = hypot(op.trm.c, op.trm.d)
        let uAlong = aLen > 1e-6 ? CGPoint(x: op.trm.a / aLen, y: op.trm.b / aLen) : CGPoint(x: 1, y: 0)
        let uCross = cLen > 1e-6 ? CGPoint(x: op.trm.c / cLen, y: op.trm.d / cLen) : CGPoint(x: 0, y: 1)

        let dotAlong: (CGPoint) -> CGFloat = { $0.x * uAlong.x + $0.y * uAlong.y }
        let dotCross: (CGPoint) -> CGFloat = { $0.x * uCross.x + $0.y * uCross.y }

        let corners = [
            CGPoint(x: targetRect.minX, y: targetRect.minY),
            CGPoint(x: targetRect.maxX, y: targetRect.minY),
            CGPoint(x: targetRect.maxX, y: targetRect.maxY),
            CGPoint(x: targetRect.minX, y: targetRect.maxY)
        ]
        let tAlongVals = corners.map(dotAlong)
        let tCrossVals = corners.map(dotCross)
        let tAlongMin = tAlongVals.min()!
        let tAlongMax = tAlongVals.max()!
        let tCrossMin = tCrossVals.min()!
        let tCrossMax = tCrossVals.max()!

        // 1. Strict cross-axis check (line height check) so adjacent lines above/below are never touched
        let pBottom = CGPoint(x: 0, y: -0.20).applying(op.trm)
        let pTop = CGPoint(x: 0, y: 0.78).applying(op.trm)
        let runCrossMin = min(dotCross(pBottom), dotCross(pTop))
        let runCrossMax = max(dotCross(pBottom), dotCross(pTop))
        let runCrossH = max(1.0, runCrossMax - runCrossMin)
        let crossTol: CGFloat = 1.5
        let crossOverlap = max(0, min(runCrossMax, tCrossMax + crossTol) - max(runCrossMin, tCrossMin - crossTol))
        let crossMid = dotCross(CGPoint(x: 0, y: 0.35).applying(op.trm))
        let midInside = crossMid >= tCrossMin - crossTol && crossMid <= tCrossMax + crossTol
        guard midInside || (crossOverlap / runCrossH >= 0.55) else {
            return nil
        }

        // Tightened along-axis tolerance (`1.5 pt`) prevents clipping neighboring words or adjacent table columns
        let alongTol: CGFloat = 1.5
        let targetAlongMin = tAlongMin - alongTol
        let targetAlongMax = tAlongMax + alongTol

        let fullAlong0 = dotAlong(op.startPagePt)
        let fullAlong1 = dotAlong(op.endPagePt)
        let fullMin = min(fullAlong0, fullAlong1)
        let fullMax = max(fullAlong0, fullAlong1)

        // 2. For TJ arrays (except single-span `/EIUnicodeRun` blocks): fast-path whole removal or per-segment stripping
        if !op.isEIUnicodeRunBlock, op.op == "TJ", op.operandTok.kind == .array {
            if fullMin >= targetAlongMin && fullMax <= targetAlongMax {
                return removalReplacementPreservingAdvance(for: op)
            }

            let elements = tokenizeTJArrayInner(arrayTok: op.operandTok, in: bytes)
            guard !elements.isEmpty else { return nil }

            let rawDenom = op.fontSize * op.horizScale
            let denom = abs(rawDenom) > 1e-4 ? rawDenom : 1.0
            var cursorTS: CGFloat = 0
            var totalStrings = 0
            var matchedStrings = 0
            var rebuiltParts: [Data] = []
            var pendingKerningDelta: CGFloat = 0

            func flushKerningIfNeeded() {
                if abs(pendingKerningDelta) > 0.5 {
                    rebuiltParts.append(Data(String(format: "%.1f", Double(pendingKerningDelta)).utf8))
                    pendingKerningDelta = 0
                }
            }

            for elem in elements {
                if elem.kind == .literal {
                    totalStrings += 1
                    let segAdv = estimateStringAdvanceInTextSpace(
                        token: elem,
                        in: bytes,
                        metrics: op.metrics,
                        fontSize: op.fontSize,
                        horizScale: op.horizScale,
                        charSpace: op.charSpace,
                        wordSpace: op.wordSpace
                    )
                    let segStartPage = CGPoint(x: cursorTS / denom, y: 0).applying(op.trm)
                    let segEndPage = CGPoint(x: (cursorTS + segAdv) / denom, y: 0).applying(op.trm)
                    let s0 = dotAlong(segStartPage)
                    let s1 = dotAlong(segEndPage)
                    let segMin = min(s0, s1)
                    let segMax = max(s0, s1)
                    let segW = max(1.0, segMax - segMin)
                    let segMid = (segMin + segMax) * 0.5
                    let segOv = max(0, min(segMax, targetAlongMax) - max(segMin, targetAlongMin))
                    let isMatch = (segMid >= targetAlongMin && segMid <= targetAlongMax) || (segOv / segW >= 0.48)

                    if isMatch {
                        matchedStrings += 1
                        pendingKerningDelta += -(segAdv / denom) * 1000.0
                    } else {
                        flushKerningIfNeeded()
                        rebuiltParts.append(Data(bytes[elem.range]))
                    }
                    cursorTS += segAdv
                } else if elem.kind == .number, let num = elem.number(in: bytes) {
                    cursorTS += (-num / 1000.0) * denom
                    pendingKerningDelta += num
                }
            }

            guard matchedStrings > 0 else { return nil }
            if matchedStrings == totalStrings {
                return removalReplacementPreservingAdvance(for: op)
            }
            flushKerningIfNeeded()
            var rebuilt = Data("[ ".utf8)
            for (idx, part) in rebuiltParts.enumerated() {
                if idx > 0 { rebuilt.append(32) }
                rebuilt.append(part)
            }
            rebuilt.append(Data(" ] TJ".utf8))
            return rebuilt
        }

        // 3. Single-string text showing ops (`Tj`, `'`, `"`) and `/EIUnicodeRun` blocks
        let runW = max(1.0, fullMax - fullMin)
        let runMid = (fullMin + fullMax) * 0.5
        let alongOv = max(0, min(fullMax, targetAlongMax) - max(fullMin, targetAlongMin))
        let startInside = fullAlong0 >= (tAlongMin - 2.0) && fullAlong0 <= (tAlongMax + 1.5)
        if (runMid >= targetAlongMin && runMid <= targetAlongMax) || (alongOv / runW >= 0.48) || (startInside && alongOv / runW >= 0.35) {
            return removalReplacementPreservingAdvance(for: op)
        }
        return nil
    }

    static func formatCoord(_ v: CGFloat) -> String {
        let rounded = abs(v) < 1e-5 ? 0.0 : Double(v)
        return String(format: "%.3f", rounded)
            .replacingOccurrences(of: #"(\.\d*?[1-9])0+$"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\.0+$"#, with: "", options: .regularExpression)
    }

    /// Encodes `text` as a PDF literal string in `WinAnsiEncoding` (CP1252) when lossless,
    /// or returns `nil` if `text` contains non-WinAnsi Unicode characters (Hebrew, Greek, math, CJK, etc.).
    static func encodeWinAnsiLiteral(_ text: String) -> String? {
        guard let data = text.data(using: .windowsCP1252, allowLossyConversion: false) else {
            return nil
        }
        var out = "("
        out.reserveCapacity(data.count + 8)
        for b in data {
            switch b {
            case 92: out += "\\\\"
            case 40: out += "\\("
            case 41: out += "\\)"
            case 32...126:
                out.append(Character(UnicodeScalar(b)))
            default:
                out += String(format: "\\%03o", b)
            }
        }
        out += ")"
        return out
    }

    /// Manages compact per-page Type1 fonts with `/ToUnicode` CMaps paired with invisible `3 Tr` text operators
    /// for searching symbols and scripts outside WinAnsi. Reader bidi ordering varies.
    struct UnicodeSearchFontPool {
        struct PageFont {
            let alias: String
            var codeByUnicode: [String: (code: Int, width: Int)] = [:]
            var entries: [(code: Int, unicode: String, width: Int)] = []
        }

        let existingResourcesStr: String
        var fonts: [PageFont] = []
        private var nextFontSeq: Int = 1

        init(existingResourcesStr: String) {
            self.existingResourcesStr = existingResourcesStr
        }

        mutating func allocateCode(
            for unicode: String,
            widthThousandths: Int,
            addedFontRefs: [(name: String, objNum: Int)]
        ) -> (alias: String, code: Int, assignedWidth: Int) {
            let clampedWidth = max(1, min(4000, widthThousandths))
            for f in fonts {
                if let existing = f.codeByUnicode[unicode] {
                    return (f.alias, existing.code, existing.width)
                }
            }
            if fonts.isEmpty || fonts[fonts.count - 1].entries.count >= 254 {
                var alias = "EI_Uni\(nextFontSeq)"
                while existingResourcesStr.contains("/\(alias)") ||
                        addedFontRefs.contains(where: { $0.name == alias }) ||
                        fonts.contains(where: { $0.alias == alias }) {
                    nextFontSeq += 1
                    alias = "EI_Uni\(nextFontSeq)"
                }
                nextFontSeq += 1
                fonts.append(PageFont(alias: alias))
            }
            let idx = fonts.count - 1
            let code = fonts[idx].entries.count + 1 // FirstChar = 1..254
            fonts[idx].codeByUnicode[unicode] = (code, clampedWidth)
            fonts[idx].entries.append((code, unicode, clampedWidth))
            return (fonts[idx].alias, code, clampedWidth)
        }

        func finalize(
            nextObjNum: inout Int,
            extraObjects: inout [(objNum: Int, body: Data)],
            addedFontRefs: inout [(name: String, objNum: Int)]
        ) {
            for font in fonts where !font.entries.isEmpty {
                var cmap = """
                /CIDInit /ProcSet findresource begin
                12 dict begin
                begincmap
                /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
                /CMapName /Adobe-Identity-UCS def
                /CMapType 2 def
                1 begincodespacerange
                <01> <FF>
                endcodespacerange

                """
                // ISO 32000-1 / Adobe CMap allows at most 100 entries per beginbfchar block
                var offset = 0
                while offset < font.entries.count {
                    let end = min(font.entries.count, offset + 100)
                    let chunk = font.entries[offset..<end]
                    cmap += "\(chunk.count) beginbfchar\n"
                    for entry in chunk {
                        let utf16Hex = entry.unicode.utf16.map { String(format: "%04X", $0) }.joined()
                        cmap += String(format: "<%02X> <%@>\n", entry.code, utf16Hex)
                    }
                    cmap += "endbfchar\n"
                    offset = end
                }
                cmap += """
                endcmap
                CMapName currentdict /CMap defineresource pop
                end
                end
                """
                let cmapData = Data(cmap.utf8)
                let cmapObjNum = nextObjNum
                nextObjNum += 1
                var cmapBody = Data("<< /Length \(cmapData.count) >>\nstream\n".utf8)
                cmapBody.append(cmapData)
                cmapBody.append(Data("\nendstream".utf8))
                extraObjects.append((cmapObjNum, cmapBody))

                let widthsStr = font.entries.map { "\($0.width)" }.joined(separator: " ")
                let fontObjNum = nextObjNum
                nextObjNum += 1
                let fontDict = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 1 /LastChar \(font.entries.count) /Widths [ \(widthsStr) ] /ToUnicode \(cmapObjNum) 0 R >>"
                extraObjects.append((fontObjNum, Data(fontDict.utf8)))
                addedFontRefs.append((font.alias, fontObjNum))
            }
        }
    }

    static func standard14FontSpec(for fontName: String?, isBold: Bool, isItalic: Bool) -> (baseFont: String, baseKey: String) {
        let lower = (fontName ?? "").lowercased()
        let isSerif = (lower.contains("times") || lower.contains("georgia") || lower.contains("palatino") ||
                       lower.contains("garamond") || lower.contains("baskerville") || lower.contains("cambria") ||
                       (lower.contains("serif") && !lower.contains("sans")))
        let isMono = (lower.contains("courier") || lower.contains("menlo") || lower.contains("monaco") ||
                      lower.contains("consolas") || lower.contains("mono"))

        if isSerif {
            switch (isBold, isItalic) {
            case (true, true):   return ("Times-BoldItalic", "EI_TimesBI")
            case (true, false):  return ("Times-Bold",       "EI_TimesB")
            case (false, true):  return ("Times-Italic",     "EI_TimesI")
            case (false, false): return ("Times-Roman",      "EI_Times")
            }
        }
        if isMono {
            switch (isBold, isItalic) {
            case (true, true):   return ("Courier-BoldOblique", "EI_CourBI")
            case (true, false):  return ("Courier-Bold",        "EI_CourB")
            case (false, true):  return ("Courier-Oblique",     "EI_CourI")
            case (false, false): return ("Courier",             "EI_Cour")
            }
        }
        switch (isBold, isItalic) {
        case (true, true):   return ("Helvetica-BoldOblique", "EI_HelvBI")
        case (true, false):  return ("Helvetica-Bold",        "EI_HelvB")
        case (false, true):  return ("Helvetica-Oblique",     "EI_HelvI")
        case (false, false): return ("Helvetica",             "EI_Helv")
        }
    }

    /// Font resources found elsewhere in the document, so a glyph missing from one subset can be
    /// rescued from another subset of the same face.
    ///
    /// This is the common shape of a merged deck: the same typeface is embedded several times, each
    /// page's subset holding only the glyphs that page used. A character missing from page 449's
    /// subset is often present in page 12's. Referencing that font costs a dictionary entry — the
    /// object already exists in the file — so **no stream is duplicated**.
    struct SiblingFontIndex: @unchecked Sendable {
        struct Candidate {
            let objectNumber: Int
            let sourceResourceName: String
            let coverage: PDFFontEncoder.Coverage
            fileprivate let metrics: PDFFontMetricsInfo?

            init(objectNumber: Int, sourceResourceName: String, coverage: PDFFontEncoder.Coverage) {
                self.objectNumber = objectNumber
                self.sourceResourceName = sourceResourceName
                self.coverage = coverage
                self.metrics = nil
            }

            fileprivate init(
                objectNumber: Int,
                sourceResourceName: String,
                coverage: PDFFontEncoder.Coverage,
                metrics: PDFFontMetricsInfo
            ) {
                self.objectNumber = objectNumber
                self.sourceResourceName = sourceResourceName
                self.coverage = coverage
                self.metrics = metrics
            }
        }

        /// Stripped `/BaseFont` to the fonts carrying it.
        private var byBaseFont: [String: [Candidate]] = [:]
        private var byObjectNumber: [Int: Candidate] = [:]

        mutating func insert(_ candidate: Candidate, baseFont: String) {
            guard !baseFont.isEmpty, byObjectNumber[candidate.objectNumber] == nil else { return }
            byObjectNumber[candidate.objectNumber] = candidate
            byBaseFont[baseFont, default: []].append(candidate)
        }

        /// A font sharing `baseFont` that can actually render `character`.
        func candidate(for character: Character, baseFont: String, excluding excluded: Set<Int>) -> Candidate? {
            guard let candidates = byBaseFont[baseFont] else { return nil }
            let text = String(character)
            return candidates.first { candidate in
                !excluded.contains(candidate.objectNumber)
                    && PDFFontEncoder.canRender(text, with: candidate.coverage)
            }
        }

        func candidate(objectNumber: Int) -> Candidate? { byObjectNumber[objectNumber] }

        var isEmpty: Bool { byObjectNumber.isEmpty }
    }

    /// Builds the sibling index, once per document, by walking every page's `/Font` resources.
    ///
    /// Built lazily: it is only ever asked for when a replacement character cannot be written in
    /// the page's own font, which is rare. Page count is bounded so a very long document cannot
    /// turn one edit into a full-document scan.
    static func buildSiblingFontIndex(
        parser: inout PDFIncrementalFile,
        cacheHandle: DocumentCacheHandle?,
        pageLimit: Int = 400
    ) -> SiblingFontIndex {
        if let cached = cacheHandle?.siblingFontIndex() { return cached }

        var index = SiblingFontIndex()
        let pages = min(parser.totalPageCount, pageLimit)
        for pageIndex in 0..<max(0, pages) {
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData),
                  let pageDictStr = String(bytes: pageObjData[pageDictRange], encoding: .isoLatin1),
                  let resourcesData = extractResourcesDictionaryData(forPageDict: pageDictStr, parser: &parser),
                  let resourcesStr = String(data: resourcesData, encoding: .isoLatin1),
                  let fontDictStr = extractDictValue(forKey: "Font", in: resourcesStr) else {
                continue
            }

            // Only indirect references are usable: an inline font dictionary has no object number
            // to point at, so adding an alias for it would mean copying it.
            var nameToObject: [String: Int] = [:]
            let ns = fontDictStr as NSString
            if let regex = cachedRegex("/([A-Za-z0-9_.+-]+)\\s+(\\d+)\\s+\\d+\\s+R") {
                for match in regex.matches(in: fontDictStr, range: NSRange(location: 0, length: ns.length)) {
                    let name = ns.substring(with: match.range(at: 1))
                    if let objNum = Int(ns.substring(with: match.range(at: 2))) {
                        nameToObject[name] = objNum
                    }
                }
            }
            guard !nameToObject.isEmpty else { continue }

            let metrics = loadFontMetrics(
                resourcesData: resourcesData, parser: &parser, cacheHandle: cacheHandle
            )
            for (name, objNum) in nameToObject {
                guard let info = metrics[name], !info.baseFont.isEmpty else { continue }
                let coverage = PDFFontEncoder.coverage(
                    toUnicode: info.toUnicodeMap,
                    codeByteLength: info.toUnicodeCodeByteLen > 0
                        ? info.toUnicodeCodeByteLen
                        : (info.isTwoByteEncoding ? 2 : 1),
                    widthCodes: Set(info.widthsByCode.keys),
                    embedded: info.embeddedProgram,
                    type3GlyphNames: info.charProcNames,
                    glyphNameForCode: info.encodingGlyphNames,
                    symbolicByteCodes: info.needsUnicodeMap && !info.isType0 && info.encodingGlyphNames.isEmpty
                )
                index.insert(
                    SiblingFontIndex.Candidate(
                        objectNumber: objNum,
                        sourceResourceName: name,
                        coverage: coverage,
                        metrics: info
                    ),
                    baseFont: info.baseFont
                )
            }
        }

        cacheHandle?.setSiblingFontIndex(index)
        return index
    }

    /// The `/Font` and `/ColorSpace` resource names a page itself declares.
    ///
    /// This matters because replacement text is appended at **page top level**. A resource name
    /// that came from inside a Form XObject is scoped to that form's own `/Resources`, so writing
    /// it here would reference a name that does not exist at this level — it would either render
    /// nothing or, worse, pick up an unrelated resource that happens to share the name.
    static func pageResourceNames(
        in resourceDictData: Data?,
        category: String
    ) -> Set<String> {
        guard let resourceDictData,
              let resourceStr = String(data: resourceDictData, encoding: .isoLatin1),
              let categoryDict = extractDictValue(forKey: category, in: resourceStr) else {
            return []
        }
        var names: Set<String> = []
        // Keys of the sub-dictionary: every `/Name` that is followed by a value.
        let ns = categoryDict as NSString
        if let regex = cachedRegex("/([A-Za-z0-9_.+-]+)\\s*(?:\\d+\\s+\\d+\\s+R|<<|\\[|/)") {
            for match in regex.matches(in: categoryDict, range: NSRange(location: 0, length: ns.length)) {
                names.insert(ns.substring(with: match.range(at: 1)))
            }
        }
        return names
    }

    /// Writes the fill colour exactly as the content stream expressed it, so a CMYK or spot colour
    /// is not silently flattened into `rg`. A named colour space scoped to a Form XObject cannot be
    /// referenced from page level, so that case falls back to the sRGB rendering.
    static func fillColorOperator(
        for run: StyledTextRun,
        pageColorSpaceNames: Set<String>
    ) -> String {
        func rgbOperator(_ color: NSColor) -> String {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            return "\(String(format: "%.4f", Double(srgb.redComponent))) "
                + "\(String(format: "%.4f", Double(srgb.greenComponent))) "
                + "\(String(format: "%.4f", Double(srgb.blueComponent))) rg"
        }

        guard let spec = run.colorSpec else { return rgbOperator(run.color) }
        func numbers(_ values: [CGFloat]) -> String {
            values.map { String(format: "%.4f", Double($0)) }.joined(separator: " ")
        }

        switch spec {
        case .gray(let g):
            return "\(String(format: "%.4f", Double(g))) g"
        case .rgb(let r, let g, let b):
            return "\(numbers([r, g, b])) rg"
        case .cmyk(let c, let m, let y, let k):
            return "\(numbers([c, m, y, k])) k"
        case .spaced(let name, let components, let patternName):
            // Only reference a colour space the page itself declares.
            if let name, pageColorSpaceNames.contains(name), patternName == nil, !components.isEmpty {
                return "/\(name) cs \(numbers(components)) scn"
            }
            return rgbOperator(spec.displayColor)
        case .originalBytes:
            return rgbOperator(spec.displayColor)
        }
    }

    /// Text state operators for a run, emitted only when they differ from the PDF's defaults so
    /// the output stays readable. `Tz` is a percentage in the file while the run stores a ratio.
    static func textStateOperators(
        for run: StyledTextRun,
        emittedWordSpacing: CGFloat
    ) -> String {
        var parts: [String] = []
        if abs(run.charSpace) > 1e-6 { parts.append("\(formatCoord(run.charSpace)) Tc") }
        if abs(emittedWordSpacing) > 1e-6 { parts.append("\(formatCoord(emittedWordSpacing)) Tw") }
        if abs(run.horizScale - 1.0) > 1e-6 { parts.append("\(formatCoord(run.horizScale * 100)) Tz") }
        if abs(run.textRise) > 1e-6 { parts.append("\(formatCoord(run.textRise)) Ts") }
        return parts.isEmpty ? "" : parts.joined(separator: " ") + " "
    }

    static func hexStringLiteral(_ bytes: [UInt8]) -> String {
        "<" + bytes.map { String(format: "%02X", $0) }.joined() + ">"
    }

    /// The text-showing operator for a segment.
    ///
    /// Normally a plain `Tj`. A two-byte font that needs word spacing gets a `TJ` array instead,
    /// because `Tw` is defined only for the single-byte code 32 (PDF 32000-1 §9.3.3) and so has
    /// no effect at all on an `Identity-H` run. Without this a justified Type0 line would be
    /// written with its spacing silently dropped, leaving the glyphs tight while the advance
    /// arithmetic assumed they were spread.
    static func showOperator(
        _ text: String,
        coverage: PDFFontEncoder.Coverage,
        wordSpace: CGFloat,
        fontSize: CGFloat
    ) -> String? {
        if coverage.codeByteLength >= 2, abs(wordSpace) > 1e-6 {
            let adjustment = PDFFontEncoder.wordSpacingAsTJAdjustment(wordSpace, fontSize: fontSize)
            if let array = PDFFontEncoder.justifiedTJArray(
                text, with: coverage, adjustmentAfterSpace: adjustment
            ) {
                return array + " TJ"
            }
        }
        guard let bytes = PDFFontEncoder.encode(text, with: coverage) else { return nil }
        return hexStringLiteral(bytes) + " Tj"
    }

    static func appendStyledTextRuns(
        _ runs: [StyledTextRun],
        existingResourceDictData: Data?,
        fontMetrics: [String: PDFFontMetricsInfo] = [:],
        justifyToMeasure: CGFloat? = nil,
        siblingIndexProvider: () -> SiblingFontIndex = { SiblingFontIndex() },
        allocatedFonts: inout [String: String],
        unicodeFontPool: inout UnicodeSearchFontPool,
        nextObjNum: inout Int,
        extraObjects: inout [(objNum: Int, body: Data)],
        addedFontRefs: inout [(name: String, objNum: Int)],
        to content: inout Data
    ) {
        let existingStr = existingResourceDictData.flatMap { String(data: $0, encoding: .isoLatin1) } ?? ""
        let pageFontNames = pageResourceNames(in: existingResourceDictData, category: "Font")
        let pageColorSpaceNames = pageResourceNames(in: existingResourceDictData, category: "ColorSpace")

        // Built at most once, and only if some character cannot be written in the page's own font.
        var siblingIndex: SiblingFontIndex?
        func siblings() -> SiblingFontIndex {
            if let siblingIndex { return siblingIndex }
            let built = siblingIndexProvider()
            siblingIndex = built
            return built
        }

        /// Allocates a resource name that does not collide with the page's own.
        func uniqueAlias(preferred: String) -> String {
            var alias = preferred
            var suffix = 2
            while existingStr.contains("/\(alias)") || addedFontRefs.contains(where: { $0.name == alias }) {
                alias = "\(preferred)\(suffix)"
                suffix += 1
            }
            return alias
        }

        func standard14Alias(fontName: String?, isBold: Bool, isItalic: Bool) -> String {
            let (baseFont, baseKey) = standard14FontSpec(for: fontName, isBold: isBold, isItalic: isItalic)
            if let existing = allocatedFonts[baseKey] { return existing }
            let alias = uniqueAlias(preferred: baseKey)
            let objNum = nextObjNum
            nextObjNum += 1
            let fontDict = "<< /Type /Font /Subtype /Type1 /BaseFont /\(baseFont) /Encoding /WinAnsiEncoding >>"
            extraObjects.append((objNum, Data(fontDict.utf8)))
            addedFontRefs.append((alias, objNum))
            allocatedFonts[baseKey] = alias
            return alias
        }

        /// Points a fresh page-level alias at a font object that already exists in the document.
        /// Only a dictionary entry is added: the font's stream is not duplicated.
        func siblingAlias(objectNumber: Int) -> String {
            let key = "EI_SIB_\(objectNumber)"
            if let existing = allocatedFonts[key] { return existing }
            let alias = uniqueAlias(preferred: "EISib\(objectNumber)")
            addedFontRefs.append((alias, objectNumber))
            allocatedFonts[key] = alias
            return alias
        }

        /// Writes a trait-matched installed face as an unembedded `/TrueType` font with accurate
        /// metrics. Unembedded on purpose: macOS ships faces as `.ttc` collections and a raw `.ttc`
        /// is not a valid `/FontFile2`, so embedding one would produce a file that renders nowhere.
        func unembeddedAlias(for font: NSFont) -> String? {
            guard let spec = PDFFontEncoder.unembeddedTrueTypeFont(for: font) else { return nil }
            let key = "EI_TT_\(spec.postScriptName)"
            if let existing = allocatedFonts[key] { return existing }

            let alias = uniqueAlias(preferred: "EI_\(spec.postScriptName.prefix(16).filter { $0.isLetter || $0.isNumber })")

            let descriptorNum = nextObjNum
            nextObjNum += 1
            extraObjects.append((descriptorNum, Data(spec.descriptorDictionary.utf8)))

            let toUnicodeNum = nextObjNum
            nextObjNum += 1
            let cmapBytes = Data(spec.toUnicodeCMap.utf8)
            let cmapObject = "<< /Length \(cmapBytes.count) >>\nstream\n\(spec.toUnicodeCMap)\nendstream"
            extraObjects.append((toUnicodeNum, Data(cmapObject.utf8)))

            let fontNum = nextObjNum
            nextObjNum += 1
            let widths = spec.widths.map(String.init).joined(separator: " ")
            let fontDict = """
            << /Type /Font /Subtype /TrueType /BaseFont /\(spec.postScriptName) \
            /FirstChar \(spec.firstChar) /LastChar \(spec.firstChar + spec.widths.count - 1) \
            /Widths [\(widths)] /FontDescriptor \(descriptorNum) 0 R \
            /Encoding /WinAnsiEncoding /ToUnicode \(toUnicodeNum) 0 R >>
            """
            extraObjects.append((fontNum, Data(fontDict.utf8)))
            addedFontRefs.append((alias, fontNum))
            allocatedFonts[key] = alias
            return alias
        }

        // Re-justification. The runs of one line share a measure, so the extra width is worked out
        // once for the whole line and then spread over every space it contains. The advances come
        // from the fonts' own `/Widths` and `/W`, which is the only measurement that agrees with
        // what the saved file will actually draw.
        let justifiedWordSpace: CGFloat = {
            guard let measure = justifyToMeasure, measure > 0, !runs.isEmpty else { return 0 }
            let lineText = runs.map(\.text).joined()
            let spaces = PDFTextBlockModel.Justifier.spaceCount(in: lineText)
            guard spaces > 0 else { return 0 }

            var natural: CGFloat = 0
            for run in runs where !run.text.isEmpty {
                let resource = run.resourceName.flatMap { pageFontNames.contains($0) ? $0 : nil }
                natural += advance(
                    of: run.text,
                    metrics: resource.flatMap { fontMetrics[$0] },
                    coverage: nil,
                    run: run.withWordSpace(0),
                    fontSize: max(4.0, run.fontSize)
                )
            }

            // Asked for as a single-byte amount: this is the spacing in points, and a two-byte
            // run converts it to a `TJ` adjustment when it is written.
            return PDFFontEncoder.justification(
                naturalWidth: natural,
                measure: measure,
                spaceCount: spaces,
                fontSize: runs.map(\.fontSize).max() ?? 0,
                codeByteLength: 1
            ).wordSpacing
        }()

        // Where the previous run on this line finished, measured from what was written rather
        // than from the editor's own layout.
        var previousEndAlong: CGFloat?
        var previousCross: CGFloat?

        for original in runs where !original.text.isEmpty {
            let run = justifiedWordSpace != 0 ? original.withWordSpace(justifiedWordSpace) : original
            let fSize = max(4.0, run.fontSize)
            let cosA = run.cosAngle
            let sinA = run.sinAngle

            // The original resource is only usable when the page itself declares it. A form-scoped
            // name would not resolve at page level, so it is treated as unavailable.
            let originalResource: String? = run.resourceName.flatMap { name in
                pageFontNames.contains(name) ? name : nil
            }
            let metrics = originalResource.flatMap { fontMetrics[$0] }
            let coverage: PDFFontEncoder.Coverage? = metrics.map { info in
                PDFFontEncoder.coverage(
                    toUnicode: info.toUnicodeMap,
                    codeByteLength: info.toUnicodeCodeByteLen > 0
                        ? info.toUnicodeCodeByteLen
                        : (info.isTwoByteEncoding ? 2 : 1),
                    widthCodes: Set(info.widthsByCode.keys),
                    embedded: info.embeddedProgram,
                    type3GlyphNames: info.charProcNames,
                    glyphNameForCode: info.encodingGlyphNames,
                    symbolicByteCodes: info.needsUnicodeMap && !info.isType0 && info.encodingGlyphNames.isEmpty
                )
            }

            // Word spacing cannot be expressed with `Tw` for a two-byte font (PDF 32000-1 §9.3.3).
            let codeByteLength = coverage?.codeByteLength ?? 1
            let emittedWordSpacing = PDFFontEncoder.wordSpacingToEmit(
                requested: run.wordSpace, codeByteLength: codeByteLength
            )
            assert(
                codeByteLength < 2 || emittedWordSpacing == 0,
                "Tw must never be written for a two-byte font"
            )

            // The stand-in, not the editor's font. `editorFont` returns the document's own
            // embedded face when it can be opened, and that face is the one missing the glyph the
            // reader just typed: measuring it wrote `/Widths` entries of 0 and the viewer then
            // drew the whole segment at a single pen position.
            let substituteFont = PDFFontResolver.standInFont(
                for: metrics?.traits ?? PDFFontResolver.Traits(
                    baseFont: run.fontName ?? "",
                    isBold: run.isBold,
                    isItalic: run.isItalic
                ),
                size: fSize
            )
            let substituteName = substituteFont.flatMap { PDFFontEncoder.unembeddedTrueTypeFont(for: $0) }?.postScriptName

            let ownBaseFont = metrics?.baseFont ?? ""
            let segments = PDFFontEncoder.segments(
                for: run.text,
                originalResource: originalResource,
                coverage: coverage,
                siblingLookup: { character in
                    // Only consulted for a character the page's own font cannot write, which is
                    // what keeps the document-wide scan off the common path.
                    guard !ownBaseFont.isEmpty else { return nil }
                    guard let found = siblings().candidate(
                        for: character, baseFont: ownBaseFont, excluding: []
                    ) else { return nil }
                    return (name: found.sourceResourceName, objectNumber: found.objectNumber)
                },
                substituteName: substituteName
            )

            let colorOp = fillColorOperator(for: run, pageColorSpaceNames: pageColorSpaceNames)
            let stateOps = textStateOperators(for: run, emittedWordSpacing: emittedWordSpacing)

            // Each segment is positioned with its own absolute `Tm`, so a changed advance earlier
            // in the run can never shift what follows. Two rules hold the pen honest:
            //
            // 1. A segment is measured with the font it is actually written in. Drawing in one
            //    face and advancing by another's widths left the next segment in the wrong place.
            // 2. A way of writing that cannot carry the text steps down to the next one instead
            //    of giving up. It used to `break` out of the switch, which wrote nothing *and*
            //    left the pen where it was, so the following segment was drawn on top of the
            //    characters that had just vanished.
            //
            // If every way fails the text is left out and the pen stays put, which the edit
            // check then sees as text lost and refuses the whole edit — loudly, not silently.
            // A run never starts before the one before it on the same line has finished.
            //
            // Each run's origin comes from the editor's AppKit layout, while the glyphs inside it
            // advance by the PDF's own widths. The two agree on a run's total width and nowhere
            // in between, so a run could be handed a start that the previous run's text had
            // already reached — one line here began 30 pt before its neighbour ended, and the
            // words were drawn through each other. A start beyond the previous end is left alone,
            // so a deliberate gap such as a tab stop or a table column still holds.
            let alongAxis = CGPoint(x: cosA, y: sinA)
            let crossAxis = CGPoint(x: -sinA, y: cosA)
            let runCross = run.x * crossAxis.x + run.baselineY * crossAxis.y
            var runStartAlong = run.x * alongAxis.x + run.baselineY * alongAxis.y
            if let previousEndAlong, let previousCross,
               abs(previousCross - runCross) <= 0.3 * fSize,
               runStartAlong < previousEndAlong {
                runStartAlong = previousEndAlong
            }
            let originX = runStartAlong * alongAxis.x + runCross * crossAxis.x
            let originY = runStartAlong * alongAxis.y + runCross * crossAxis.y

            var cursor: CGFloat = 0
            var queue: [PDFFontEncoder.Segment] = segments
            var steps = 0
            let stepLimit = segments.count * 5 + 16
            while !queue.isEmpty, steps < stepLimit {
                steps += 1
                let segment = queue.removeFirst()
                let x = originX + cosA * cursor
                let y = originY + sinA * cursor
                let tm = "\(formatCoord(cosA)) \(formatCoord(sinA)) \(formatCoord(-sinA)) "
                    + "\(formatCoord(cosA)) \(formatCoord(x)) \(formatCoord(y)) Tm"

                /// Puts this segment back at the head of the queue to be written another way.
                func stepDown(to rung: PDFFontEncoder.Strategy?) {
                    guard let rung else { return }
                    queue.insert(PDFFontEncoder.Segment(text: segment.text, strategy: rung), at: 0)
                }
                /// The next way down for a segment the current one could not write.
                let belowDocumentFont: PDFFontEncoder.Strategy = substituteName
                    .map { PDFFontEncoder.Strategy.unembeddedTrueType(postScriptName: $0) } ?? .standard14

                switch segment.strategy {
                case .originalResource(let name):
                    guard let coverage, let show = showOperator(
                        segment.text, coverage: coverage,
                        wordSpace: run.wordSpace, fontSize: fSize
                    ) else {
                        stepDown(to: belowDocumentFont)
                        break
                    }
                    let cmd = "\nq \(colorOp) BT /\(name) \(formatCoord(fSize)) Tf \(stateOps)\(tm) "
                        + "\(show) ET Q\n"
                    content.append(Data(cmd.utf8))
                    cursor += advance(of: segment.text, metrics: metrics, coverage: coverage, run: run, fontSize: fSize)

                case .siblingResource(_, let objectNumber):
                    // Encode against the *sibling's* own coverage, not the page font's: the point
                    // of using it is that its encoding carries a glyph the page font lacks.
                    guard let candidate = siblings().candidate(objectNumber: objectNumber),
                          let show = showOperator(
                              segment.text, coverage: candidate.coverage,
                              wordSpace: run.wordSpace, fontSize: fSize
                          ) else {
                        stepDown(to: belowDocumentFont)
                        break
                    }
                    let alias = siblingAlias(objectNumber: objectNumber)
                    let cmd = "\nq \(colorOp) BT /\(alias) \(formatCoord(fSize)) Tf \(stateOps)\(tm) "
                        + "\(show) ET Q\n"
                    content.append(Data(cmd.utf8))
                    cursor += advance(
                        of: segment.text,
                        metrics: candidate.metrics ?? metrics,
                        coverage: candidate.coverage,
                        run: run,
                        fontSize: fSize
                    )

                case .unembeddedTrueType:
                    if let substituteFont, let alias = unembeddedAlias(for: substituteFont),
                       let literal = encodeWinAnsiLiteral(segment.text) {
                        let cmd = "\nq \(colorOp) BT /\(alias) \(formatCoord(fSize)) Tf \(stateOps)\(tm) "
                            + "\(literal) Tj ET Q\n"
                        content.append(Data(cmd.utf8))
                        cursor += substituteAdvance(of: segment.text, font: substituteFont, run: run)
                    } else {
                        stepDown(to: .standard14)
                    }

                case .standard14:
                    let (baseFont, _) = standard14FontSpec(
                        for: run.fontName, isBold: run.isBold, isItalic: run.isItalic
                    )
                    guard let literal = encodeWinAnsiLiteral(segment.text) else {
                        // Outside WinAnsi there is nothing a Standard-14 font can draw, so the
                        // text goes to outlines rather than being dropped with a gap left for it.
                        stepDown(to: .vectorOutlines)
                        break
                    }
                    let alias = standard14Alias(
                        fontName: run.fontName, isBold: run.isBold, isItalic: run.isItalic
                    )
                    let cmd = "\nq \(colorOp) BT /\(alias) \(formatCoord(fSize)) Tf \(stateOps)\(tm) "
                        + "\(literal) Tj ET Q\n"
                    content.append(Data(cmd.utf8))
                    // Measured in the Standard-14 face that was just named, not in the stand-in:
                    // the two are different faces with different widths.
                    cursor += substituteAdvance(
                        of: segment.text,
                        font: NSFont(name: baseFont, size: fSize)
                            ?? substituteFont
                            ?? NSFont(name: "Helvetica", size: fSize),
                        run: run
                    )

                case .vectorOutlines:
                    // Outlines plus an invisible /ToUnicode twin, so symbols and non-Latin scripts
                    // stay crisp and remain searchable and selectable.
                    let srgb = run.color.usingColorSpace(.sRGB) ?? run.color
                    let segmentRun = StyledTextRun(
                        text: segment.text,
                        x: x, baselineY: y,
                        fontSize: fSize,
                        isBold: run.isBold, isItalic: run.isItalic,
                        color: run.color,
                        fontName: run.fontName,
                        cosAngle: cosA, sinAngle: sinA,
                        resourceName: run.resourceName,
                        charSpace: run.charSpace, wordSpace: emittedWordSpacing,
                        horizScale: run.horizScale, textRise: run.textRise,
                        colorSpec: run.colorSpec
                    )
                    appendMixedOrUnicodeRun(
                        segmentRun,
                        r: String(format: "%.4f", Double(srgb.redComponent)),
                        g: String(format: "%.4f", Double(srgb.greenComponent)),
                        b: String(format: "%.4f", Double(srgb.blueComponent)),
                        fontAliasResolver: { standard14Alias(fontName: $0, isBold: $1, isItalic: $2) },
                        unicodeFontPool: &unicodeFontPool,
                        addedFontRefs: addedFontRefs,
                        to: &content
                    )
                    cursor += substituteAdvance(of: segment.text, font: substituteFont, run: run)
                }
            }

            previousEndAlong = runStartAlong + cursor
            previousCross = runCross
        }
    }

    /// Advance of `text` in page points using the PDF's own `/Widths` / `/W` indexed by the
    /// font's encoded glyph/CID code (never raw Unicode scalar values).
    static func advance(
        of text: String,
        metrics: PDFFontMetricsInfo?,
        coverage: PDFFontEncoder.Coverage? = nil,
        run: StyledTextRun,
        fontSize: CGFloat
    ) -> CGFloat {
        guard let metrics else {
            return substituteAdvance(of: text, font: nil, run: run)
        }
        let encodedCodes: [Int]
        if let coverage, let codes = PDFFontEncoder.codes(for: text, with: coverage) {
            encodedCodes = codes
        } else {
            let inverse = PDFFontEncoder.inverseToUnicode(metrics.toUnicodeMap)
            var resolved: [Int] = []
            resolved.reserveCapacity(text.count)
            for scalar in text.unicodeScalars {
                let key = String(scalar)
                if let mapped = inverse[key] {
                    resolved.append(mapped)
                } else if let diffCode = metrics.encodingDiffs.first(where: { $0.value == key })?.key {
                    resolved.append(diffCode)
                } else if !metrics.isType0, let winCode = PDFFontEncoder.winAnsiCode(for: scalar) {
                    resolved.append(Int(winCode))
                } else {
                    resolved.append(Int(scalar.value))
                }
            }
            encodedCodes = resolved
        }

        var total: CGFloat = 0
        for code in encodedCodes {
            let em = metrics.widthEm(forCode: code, fallbackByte: (0...255).contains(code) ? UInt8(code) : nil)
            total += em * fontSize * run.horizScale
            total += run.charSpace * run.horizScale
        }
        let spaceCount = text.unicodeScalars.reduce(into: 0) { count, scalar in
            if scalar == " " { count += 1 }
        }
        if spaceCount > 0 {
            total += CGFloat(spaceCount) * run.wordSpace * run.horizScale
        }
        return total
    }

    /// Advance using a real installed face, for segments written in a substitute font.
    static func substituteAdvance(
        of text: String,
        font: NSFont?,
        run: StyledTextRun
    ) -> CGFloat {
        guard let font else {
            // A crude but bounded estimate, used only when no face could be resolved at all.
            return CGFloat(text.count) * run.fontSize * 0.5 * run.horizScale
        }
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        let spacing = CGFloat(text.count) * run.charSpace
            + CGFloat(text.filter { $0 == " " }.count) * run.wordSpace
        return (measured + spacing) * run.horizScale
    }

    /// Lays out a run containing non-WinAnsi characters via CoreText so:
    /// 1. Pure-WinAnsi LTR runs stay crisp native PDF Type1 `Tj` text,
    /// 2. Non-WinAnsi symbols (`→`, `≥`, `≤`, `α`, `β`, `μ`) and RTL scripts (Hebrew, Arabic) emit crisp CoreText
    ///    vector glyph paths **paired with** an invisible `3 Tr` `/ToUnicode` Type1 text operator in CoreText's
    ///    visual glyph order. The editor separately retains logical order for the next edit.
    static func appendMixedOrUnicodeRun(
        _ run: StyledTextRun,
        r: String,
        g: String,
        b: String,
        fontAliasResolver: (String?, Bool, Bool) -> String,
        unicodeFontPool: inout UnicodeSearchFontPool,
        addedFontRefs: [(name: String, objNum: Int)],
        to content: inout Data
    ) {
        let fSize = max(4.0, run.fontSize)
        let (stdBaseFont, _) = standard14FontSpec(for: run.fontName, isBold: run.isBold, isItalic: run.isItalic)
        var baseCTFont = CTFontCreateWithName(stdBaseFont as CFString, fSize, nil)
        if let fName = run.fontName, !fName.isEmpty, !fName.hasPrefix(".") {
            let candidate = CTFontCreateWithName(fName as CFString, fSize, nil)
            var traits: CTFontSymbolicTraits = []
            if run.isBold { traits.insert(.boldTrait) }
            if run.isItalic { traits.insert(.italicTrait) }
            if !traits.isEmpty,
               let styled = CTFontCreateCopyWithSymbolicTraits(candidate, fSize, nil, traits, traits) {
                baseCTFont = styled
            } else {
                baseCTFont = candidate
            }
        }
        let nsText = run.text as NSString
        let attrStr = NSAttributedString(string: run.text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): baseCTFont
        ])
        let ctLine = CTLineCreateWithAttributedString(attrStr as CFAttributedString)
        let ctRuns = (CTLineGetGlyphRuns(ctLine) as? [CTRun]) ?? []
        let cosA = run.cosAngle
        let sinA = run.sinAngle
        let cmTransform = "\(formatCoord(cosA)) \(formatCoord(sinA)) \(formatCoord(-sinA)) \(formatCoord(cosA)) \(formatCoord(run.x)) \(formatCoord(run.baselineY)) cm"

        struct PreparedRunOps {
            let pathOps: String
            let textOps: String
            let originX: CGFloat
            let originY: CGFloat
        }
        var preparedRuns: [PreparedRunOps] = []

        for ctRun in ctRuns {
            let glyphCount = CTRunGetGlyphCount(ctRun)
            guard glyphCount > 0 else { continue }
            let status = CTRunGetStatus(ctRun)
            let isRTLRun = status.contains(.rightToLeft)
            let strRange = CTRunGetStringRange(ctRun)
            guard strRange.location != kCFNotFound,
                  strRange.location >= 0,
                  strRange.location + strRange.length <= nsText.length else { continue }
            let runSubText = nsText.substring(with: NSRange(location: strRange.location, length: strRange.length))
            guard !runSubText.isEmpty else { continue }

            var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
            var positions = [CGPoint](repeating: .zero, count: glyphCount)
            var advances = [CGSize](repeating: .zero, count: glyphCount)
            var stringIndices = [CFIndex](repeating: 0, count: glyphCount)
            CTRunGetGlyphs(ctRun, CFRangeMake(0, glyphCount), &glyphs)
            CTRunGetPositions(ctRun, CFRangeMake(0, glyphCount), &positions)
            CTRunGetAdvances(ctRun, CFRangeMake(0, glyphCount), &advances)
            CTRunGetStringIndices(ctRun, CFRangeMake(0, glyphCount), &stringIndices)

            let attrs = CTRunGetAttributes(ctRun) as NSDictionary
            let runFont = (attrs[kCTFontAttributeName as String] as! CTFont?) ?? baseCTFont

            // LastResort draws a real outline for a *missing* character. ActualText
            // would still pass the readback check. Reject the entire segment before
            // emitting either its outlines or its searchable counterpart.
            guard !CTFontGetSymbolicTraits(runFont).contains(.colorGlyphsTrait),
                  !(CTFontCopyPostScriptName(runFont) as String).lowercased().contains("lastresort"),
                  !glyphs.contains(0) else { return }

            // Fast path: LTR pure-WinAnsi segment stays native searchable Type1 `Tj` text when the entire line is pure LTR WinAnsi
            if ctRuns.count == 1, !isRTLRun,
               let winAnsi = encodeWinAnsiLiteral(runSubText) {
                let alias = fontAliasResolver(run.fontName, run.isBold, run.isItalic)
                let startPos = positions[0]
                let wx = run.x + startPos.x * cosA - startPos.y * sinA
                let wy = run.baselineY + startPos.x * sinA + startPos.y * cosA
                let tm = "\(formatCoord(cosA)) \(formatCoord(sinA)) \(formatCoord(-sinA)) \(formatCoord(cosA)) \(formatCoord(wx)) \(formatCoord(wy)) Tm"
                let cmd = "\nq \(r) \(g) \(b) rg BT /\(alias) \(formatCoord(fSize)) Tf \(tm) \(winAnsi) Tj ET Q\n"
                content.append(Data(cmd.utf8))
                continue
            }

            // Emit vector outlines in CoreText's visual left-to-right glyph order.
            var pathOps = ""
            for i in 0..<glyphCount {
                guard let gPath = CTFontCreatePathForGlyph(runFont, glyphs[i], nil), !gPath.isEmpty else {
                    let index = stringIndices[i]
                    guard index >= 0, index < nsText.length,
                          let scalar = UnicodeScalar(nsText.character(at: index)),
                          scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint
                    else { return }
                    continue
                }
                let ox = positions[i].x
                let oy = positions[i].y
                var cur = CGPoint.zero
                var subStart = CGPoint.zero
                gPath.applyWithBlock { elemPtr in
                    let elem = elemPtr.pointee
                    switch elem.type {
                    case .moveToPoint:
                        let p = elem.points[0]
                        cur = p
                        subStart = p
                        pathOps += "\(formatCoord(p.x + ox)) \(formatCoord(p.y + oy)) m\n"
                    case .addLineToPoint:
                        let p = elem.points[0]
                        cur = p
                        pathOps += "\(formatCoord(p.x + ox)) \(formatCoord(p.y + oy)) l\n"
                    case .addQuadCurveToPoint:
                        let c = elem.points[0]
                        let p1 = elem.points[1]
                        let cp1 = CGPoint(x: cur.x + (2.0 / 3.0) * (c.x - cur.x), y: cur.y + (2.0 / 3.0) * (c.y - cur.y))
                        let cp2 = CGPoint(x: p1.x + (2.0 / 3.0) * (c.x - p1.x), y: p1.y + (2.0 / 3.0) * (c.y - p1.y))
                        cur = p1
                        pathOps += "\(formatCoord(cp1.x + ox)) \(formatCoord(cp1.y + oy)) \(formatCoord(cp2.x + ox)) \(formatCoord(cp2.y + oy)) \(formatCoord(p1.x + ox)) \(formatCoord(p1.y + oy)) c\n"
                    case .addCurveToPoint:
                        let p0 = elem.points[0]
                        let p1 = elem.points[1]
                        let p2 = elem.points[2]
                        cur = p2
                        pathOps += "\(formatCoord(p0.x + ox)) \(formatCoord(p0.y + oy)) \(formatCoord(p1.x + ox)) \(formatCoord(p1.y + oy)) \(formatCoord(p2.x + ox)) \(formatCoord(p2.y + oy)) c\n"
                    case .closeSubpath:
                        cur = subStart
                        pathOps += "h\n"
                    @unknown default:
                        break
                    }
                }
            }

            if pathOps.isEmpty && runSubText.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) {
                return
            }

            // Emit paired `3 Tr` runs and glyphs in CoreText's visual left-to-right order
            // (matching Quartz's PDF stream so PDFKit BiDi reconstructs logical reading order).
            let runEndUTF16 = strRange.location + strRange.length
            // A mark can precede its base in the glyph array. Resolve
            // composed sequences first so its zero advance cannot hide a
            // letter, and account for every glyph belonging to the cluster.
            var clusters: [Int: (x: CGFloat, width: CGFloat)] = [:]
            var visualStarts: [Int] = []
            for i in 0..<glyphCount {
                let index = stringIndices[i]
                guard index >= strRange.location, index < runEndUTF16 else { return }
                let start = max(strRange.location, nsText.rangeOfComposedCharacterSequence(at: index).location)
                if clusters[start] == nil {
                    clusters[start] = (positions[i].x, 0)
                    visualStarts.append(start)
                }
                if advances[i].width > 0, clusters[start]?.width == 0 {
                    clusters[start]?.x = positions[i].x
                }
                clusters[start]?.width += advances[i].width
            }
            let starts = visualStarts.sorted()
            guard starts.first == strRange.location else { return }
            let ends = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst() + [runEndUTF16]))
            var activeAlias: String? = nil
            var tjTokens: [String] = []
            var pendingHex = ""
            var textOps = ""
            let originX = positions[0].x
            let originY = positions[0].y
            var cursorX = originX

            func flushHex() {
                if !pendingHex.isEmpty {
                    tjTokens.append("<\(pendingHex)>")
                    pendingHex = ""
                }
            }
            func flushTJ() {
                flushHex()
                if !tjTokens.isEmpty {
                    textOps += "[ \(tjTokens.joined(separator: " ")) ] TJ\n"
                    tjTokens.removeAll(keepingCapacity: true)
                }
            }

            func emitCode(_ unicodeChunk: String, at x: CGFloat, width: CGFloat) {
                let widthThousandths = Int((width / fSize * 1000.0).rounded())
                let allocated = unicodeFontPool.allocateCode(
                    for: unicodeChunk,
                    widthThousandths: widthThousandths,
                    addedFontRefs: addedFontRefs
                )
                if activeAlias != allocated.alias {
                    flushTJ()
                    textOps += "/\(allocated.alias) \(formatCoord(fSize)) Tf\n"
                    activeAlias = allocated.alias
                }
                let deltaX = x - cursorX
                if abs(deltaX) > 0.25 {
                    flushHex()
                    let kern = -(deltaX / fSize) * 1000.0
                    tjTokens.append(String(format: "%.1f", Double(kern)))
                    cursorX = x
                }
                pendingHex += String(format: "%02X", allocated.code)
                cursorX += (CGFloat(allocated.assignedWidth) / 1000.0) * fSize
            }
            for start in visualStarts {
                guard let cluster = clusters[start], let end = ends[start] else { return }
                let chunk = nsText.substring(with: NSRange(location: start, length: end - start))
                guard isRTLRun, chunk.unicodeScalars.count > 1 else {
                    emitCode(chunk, at: cluster.x, width: cluster.width)
                    continue
                }
                // An Arabic ligature can represent several letters. Readers
                // reorder its invisible codes, not its visible path. Give
                // each scalar a position in visual order inside the original
                // advance. Keep marks close enough to avoid a word break.
                let scalars = chunk.unicodeScalars.reversed()
                let marks = scalars.filter { CharacterSet.nonBaseCharacters.contains($0) }.count
                let share = cluster.width / CGFloat(scalars.count)
                let markWidth = min(share, 0.14 * fSize / CGFloat(max(1, marks)))
                let baseWidth = (cluster.width - CGFloat(marks) * markWidth) / CGFloat(max(1, scalars.count - marks))
                var x = cluster.x
                for scalar in scalars {
                    let width = CharacterSet.nonBaseCharacters.contains(scalar) ? markWidth : baseWidth
                    emitCode(String(scalar), at: x, width: width)
                    x += width
                }
            }
            flushTJ()

            if !pathOps.isEmpty || !textOps.isEmpty {
                preparedRuns.append(PreparedRunOps(
                    pathOps: pathOps,
                    textOps: textOps,
                    originX: originX,
                    originY: originY
                ))
            }
        }

        guard !preparedRuns.isEmpty else { return }
        let actualTextHex = encodePDFString(run.text)
        // Readers can apply bidi processing a second time to an ActualText
        // replacement spanning visual runs. Let them use the positioned
        // ToUnicode glyphs, and retain logical input for a later edit.
        let textKey = PDFFontEncoder.containsRTL(run.text) ? "EILogicalText" : "ActualText"
        var props = "/\(textKey) \(actualTextHex)"
        if run.isBold { props += " /EIBold true" }
        if run.isItalic { props += " /EIItalic true" }
        if let fam = run.fontName, !fam.isEmpty {
            props += " /EIFamily \(encodePDFString(fam))"
        }
        var block = "\nq \(cmTransform)\n/EIUnicodeRun << \(props) >> BDC\n\(r) \(g) \(b) rg\n"
        for pRun in preparedRuns where !pRun.pathOps.isEmpty {
            block += "\(pRun.pathOps)f\n"
        }
        for pRun in preparedRuns where !pRun.textOps.isEmpty {
            block += "BT 3 Tr 1 0 0 1 \(formatCoord(pRun.originX)) \(formatCoord(pRun.originY)) Tm\n\(pRun.textOps)ET\n"
        }
        block += "EMC\nQ\n"
        content.append(Data(block.utf8))
    }
}
