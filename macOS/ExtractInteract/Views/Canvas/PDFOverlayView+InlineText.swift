import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

extension PDFOverlayView {

    // MARK: - Native Preview-Style Inline Text Editing
    public func insertTextBoxAtCenter() {
        guard let pdfView = pdfView,
              let doc = pdfView.document else { return }
        let targetPage = pdfView.currentPage ?? doc.page(at: 0)
        guard let page = targetPage else { return }
        let pageIndex = doc.index(for: page)
        let pageBounds = page.bounds(for: pdfView.displayBox)

        // Cascade (+14, -14) pt whenever an existing text box already sits near the center
        var targetPoint = CGPoint(x: pageBounds.midX, y: pageBounds.midY)
        let existingBoxes = page.annotations.filter { $0.type == "FreeText" }
        var cascadeCount = 0
        while cascadeCount < 10 && existingBoxes.contains(where: { abs($0.bounds.midX - targetPoint.x) < 12 && abs($0.bounds.midY - targetPoint.y) < 12 }) {
            cascadeCount += 1
            targetPoint = CGPoint(
                x: min(pageBounds.maxX - 48, pageBounds.midX + CGFloat(cascadeCount) * 14.0),
                y: max(pageBounds.minY + 24, pageBounds.midY - CGFloat(cascadeCount) * 14.0)
            )
        }
        
        let box = PDFAnnotationEngine.shared.addFreeTextBox(
            to: page,
            pageIndex: pageIndex,
            at: targetPoint,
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
        startInlineEditing(for: box, on: page, clickPointInOverlay: nil, selectAllOnOpen: false)
        pdfView.forceRedrawAnnotations()
    }

    /// The scanner sorts by page position. TextKit needs logical order. Accept
    /// PDFKit's selection only when shaping it puts the characters back in the
    /// scanned order, within this column. Our marked content is already logical.
    static func logicalLine(_ line: PDFContentStreamEditor.InspectedTextLineResult,
                            selection: PDFSelection?) -> NSAttributedString? {
        guard let first = line.runs.first, first.fontSize >= 4, line.runs.allSatisfy({
            $0.isBold == first.isBold && $0.isItalic == first.isItalic &&
            abs($0.fontSize - first.fontSize) < 0.01 && $0.color == first.color &&
            abs($0.horizScale - 1) < 0.001 && abs($0.textRise) < 0.01 &&
            abs($0.charSpace) < 0.05 && abs($0.wordSpace) < 0.05 &&
            $0.hasActualText == first.hasActualText && $0.renderingMode == 0
        }) else { return nil }
        let source = line.runs.map(\.text).joined()
        let base = line.runs.first(where: { !PDFFontEncoder.containsRTL($0.text) }) ?? first
        let face = base.fontFamily.flatMap { NSFont(name: $0, size: first.fontSize) }
        let font = PDFAnnotationEngine.makeFont(baseFont: face ?? base.editorFont, size: first.fontSize,
                                                isBold: first.isBold, isItalic: first.isItalic)
        let logical = first.hasActualText ? source : (selection?.string ?? "").trimmingCharacters(in: .newlines)
        guard !logical.isEmpty else { return nil }
        let result = NSAttributedString(string: logical, attributes: [
            .font: font, .foregroundColor: first.color,
            .pdfFontIdentity: PDFRunFontIdentity(resourceName: nil, fontSize: first.fontSize,
                                                  isBold: first.isBold, isItalic: first.isItalic,
                                                  shapingFontName: font.fontName)
        ])
        if !first.hasActualText {
            let shaped = CTLineCreateWithAttributedString(result)
            // A different typeface or a large positioned gap can shift the line
            // even when its characters compare equal. Avoid flattening it.
            let advance = CGFloat(CTLineGetTypographicBounds(shaped, nil, nil, nil))
            guard abs(advance - line.lineRect.width) <= max(1, first.fontSize * 0.1) else { return nil }
            guard let parts = CTLineGetGlyphRuns(shaped) as? [CTRun] else { return nil }
            var visual = ""
            for part in parts {
                let span = CTRunGetStringRange(part)
                // A lam-alef ligature has two letters at one glyph position.
                // Combining marks can also have their own glyph positions.
                // Use Core Text's indices instead of reversing a string.
                let count = CTRunGetGlyphCount(part)
                guard count > 0 else { return nil }
                var indices = [CFIndex](repeating: 0, count: count)
                CTRunGetStringIndices(part, CFRangeMake(0, count), &indices)
                let starts = Set(indices).sorted()
                let limit = span.location + span.length
                guard starts.first == span.location, let last = starts.last, last < limit else { return nil }
                let ends = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst() + [limit]))
                var used = Set<Int>()
                for start in indices where used.insert(start).inserted {
                    guard let end = ends[start] else { return nil }
                    visual += (logical as NSString).substring(with: NSRange(location: start, length: end - start))
                }
            }
            guard visual == source else { return nil }
        }
        return result
    }

    /// Extracts per-run styled text (font size, font family, bold, italic, ink color) and exact PDF baseline
    /// from an existing PDF text region. Queries the content stream directly via `PDFContentStreamEditor.inspectTextLineRuns`
    /// first so Type3 fonts (e.g. Skia/Chrome PDFs with `/FontWeight 400` vs `600`) get exact weight/color/unbroken text
    /// instead of CoreGraphics's `Helvetica-Bold` fallback, falling back to `PDFSelection.attributedString` when unavailable.
    func extractNormalizedRichText(
        on page: PDFPage,
        in pdfRect: CGRect,
        fallbackText: String,
        explicitSelection: PDFSelection? = nil,
        focusPoint: CGPoint? = nil
    ) -> (attributed: NSAttributedString, exactRect: CGRect, backgroundColor: NSColor, anchorBaselinePt: CGPoint?)? {
        let style = PDFAnnotationEngine.estimateTextStyle(on: page, in: pdfRect, text: fallbackText)
        let sel: PDFSelection? = {
            if let explicitSelection {
                return explicitSelection
            }
            // Inset vertically slightly when querying by rect to avoid accidentally snagging adjacent tightly-spaced lines
            let insetDy = min(1.5, max(0, (pdfRect.height - 6.0) * 0.15))
            if let tight = page.selection(for: pdfRect.insetBy(dx: 0, dy: insetDy)),
               !(tight.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                return tight
            }
            return page.selection(for: pdfRect)
        }()
        let exactRect: CGRect = {
            if let b = sel?.bounds(for: page), !b.isNull, b.width > 1.0, b.height > 1.0 {
                // Guard against PDFKit expanding wildly beyond the requested line height
                if explicitSelection != nil || b.height <= max(pdfRect.height * 1.45, pdfRect.height + 8.0) {
                    return b
                }
            }
            return pdfRect
        }()

        // 1. Primary path: inspect true content-stream font descriptors (/FontWeight 400 vs 600), RGB colors,
        //    unbroken glyphs, and exact baseline directly from the PDF content stream.
        var inspectedAnchorBaseline: CGPoint? = nil
        if let doc = pdfView?.document {
            let pageIndex = doc.index(for: page)
            if pageIndex != NSNotFound {
                let store = PDFImageLayerStore.configureDocument(doc)
                if let baseData = store.ensureBaseData(),
                   let inspected = PDFContentStreamEditor.inspectTextLineRuns(
                       onPage: pageIndex,
                       intersectingRect: exactRect,
                       focusPoint: focusPoint,
                       inBaseData: baseData,
                       cacheHandle: PDFContentStreamEditor.documentCache(for: doc)
                   ),
                   !inspected.runs.isEmpty {
                    guard !inspected.hasUnverifiedCodes else { return nil }
                    inspectedAnchorBaseline = inspected.anchorBaseline
                    // When the rectangle held more than this one line — a text outline over a
                    // whole slide body, a selection across lines, a tab-separated label and value —
                    // the edit covers the line itself and nothing else. Keeping the wider rect
                    // would clear text the editor never showed.
                    let hasOwnRect = inspected.lineRect.width > 1.0 && inspected.lineRect.height > 1.0
                    let inspectedRect: CGRect
                    if hasOwnRect && inspected.isNarrowerThanRequest {
                        inspectedRect = inspected.lineRect
                    } else if hasOwnRect {
                        inspectedRect = exactRect.union(inspected.lineRect)
                    } else {
                        inspectedRect = exactRect
                    }
                    if inspected.runs.contains(where: { PDFFontEncoder.containsRTL($0.text) }) {
                        guard inspected.decodedTextReliable,
                              let logical = Self.logicalLine(inspected, selection: page.selection(for: inspected.lineRect))
                        else { return nil }
                        return (logical, inspectedRect, style.backgroundColor, inspectedAnchorBaseline)
                    }
                    if inspected.decodedTextReliable {
                        let out = NSMutableAttributedString()
                        for run in inspected.runs where !run.text.isEmpty {
                            // The size is used as measured. It used to be clamped to 6...96, which
                            // moved genuinely small or large text for no reason.
                            let fSize = max(0.5, run.fontSize)
                            // Prefer the font the resolver already worked out for this run: the
                            // document's own embedded typeface when CoreText can read it, otherwise
                            // the closest measured stand-in, carrying a cascade for missing glyphs.
                            // Only fall back to name-based lookup when there was no resolution at all.
                            let cleanFont: NSFont
                            if let resolved = run.editorFont {
                                cleanFont = resolved
                            } else {
                                let baseFont: NSFont? = run.fontFamily.flatMap { fam in
                                    NSFont(name: fam, size: fSize)
                                        ?? NSFontManager.shared.font(withFamily: fam, traits: [], weight: 5, size: fSize)
                                }
                                cleanFont = PDFAnnotationEngine.makeFont(
                                    baseFont: baseFont,
                                    size: fSize,
                                    isBold: run.isBold,
                                    isItalic: run.isItalic
                                )
                            }
                            let fgColor = run.color.usingColorSpace(.sRGB) ?? run.color

                            // Carry what the PDF knew and AppKit cannot model, so the write-back
                            // can re-use the document's own font and colour operator instead of
                            // inferring them from NSFont and NSColor.
                            var attributes: [NSAttributedString.Key: Any] = [
                                .font: cleanFont,
                                .foregroundColor: fgColor,
                                .pdfFontIdentity: PDFRunFontIdentity(
                                    resourceName: run.resourceName,
                                    fontSize: run.fontSize,
                                    isBold: run.isBold,
                                    isItalic: run.isItalic,
                                    shapingFontName: run.fontFamily
                                ),
                                .pdfTextState: PDFRunTextState(
                                    charSpace: run.charSpace,
                                    wordSpace: run.wordSpace,
                                    horizScale: run.horizScale,
                                    textRise: run.textRise
                                )
                            ]
                            if let spec = run.colorSpec {
                                attributes[.pdfColorSpec] = spec
                            }

                            // AppKit lays text out with the typeface's own advances while the PDF
                            // positions glyphs with /Widths times Tz plus Tc. Per-character kerning
                            // is what reconciles the two, so the editor's glyphs sit exactly where
                            // the page's do and the caret lands on the character clicked.
                            let kerned = Self.kernedAttributedString(
                                text: run.text,
                                attributes: attributes,
                                font: cleanFont,
                                run: run,
                                scale: 1.0
                            )
                            out.append(kerned)
                        }
                        if out.length > 0 {
                            return (out, inspectedRect, style.backgroundColor, inspectedAnchorBaseline)
                        }
                    }
                }
            }
        }

        // 2. Fallback path: PDFSelection.attributedString (e.g. encrypted PDFs or fonts lacking /ToUnicode)
        let out = NSMutableAttributedString()
        if let rawAttr = sel?.attributedString, rawAttr.length > 0 {
            let rawStr = rawAttr.string as NSString
            // Strip only leading/trailing newlines while preserving internal spaces and formatting
            var startLoc = 0
            var endLoc = rawStr.length
            let newlineSet = CharacterSet.newlines
            while startLoc < endLoc,
                  let scalar = UnicodeScalar(rawStr.character(at: startLoc)),
                  newlineSet.contains(scalar) {
                startLoc += 1
            }
            while endLoc > startLoc,
                  let scalar = UnicodeScalar(rawStr.character(at: endLoc - 1)),
                  newlineSet.contains(scalar) {
                endLoc -= 1
            }
            if endLoc > startLoc {
                let trimRange = NSRange(location: startLoc, length: endLoc - startLoc)
                rawAttr.enumerateAttributes(in: trimRange, options: []) { attrs, range, _ in
                    let sub = rawStr.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
                    guard !sub.isEmpty else { return }
                    var fSize = style.fontSize
                    var isBold = style.isBold
                    var isItalic = style.isItalic
                    var baseFont: NSFont? = nil
                    if let f = attrs[.font] as? NSFont {
                        baseFont = f
                        fSize = max(6.0, min(96.0, f.pointSize))
                        let traits = NSFontManager.shared.traits(of: f)
                        let lowerName = f.fontName.lowercased()
                        isBold = traits.contains(.boldFontMask)
                            || lowerName.contains("bold")
                            || lowerName.contains("semibold")
                            || lowerName.contains("heavy")
                            || lowerName.contains("black")
                            || lowerName.hasSuffix("-bd")
                        isItalic = traits.contains(.italicFontMask)
                            || lowerName.contains("italic")
                            || lowerName.contains("oblique")
                    }
                    let fgColor: NSColor
                    if let c = attrs[.foregroundColor] as? NSColor {
                        fgColor = c.usingColorSpace(.sRGB) ?? c
                    } else {
                        fgColor = style.textColor
                    }
                    let cleanFont = PDFAnnotationEngine.makeFont(baseFont: baseFont, size: fSize, isBold: isBold, isItalic: isItalic)
                    out.append(NSAttributedString(string: sub, attributes: [
                        .font: cleanFont,
                        .foregroundColor: fgColor
                    ]))
                }
            }
        }

        if out.length == 0 {
            let cleanFont = PDFAnnotationEngine.makeFont(baseFont: nil, size: style.fontSize, isBold: style.isBold, isItalic: style.isItalic)
            out.append(NSAttributedString(string: fallbackText, attributes: [
                .font: cleanFont,
                .foregroundColor: style.textColor
            ]))
        }
        return (out, exactRect, style.backgroundColor, inspectedAnchorBaseline)
    }

    /// Reconciles AppKit's text layout with the PDF's.
    ///
    /// The page positions glyphs with its own `/Widths`, scaled by `Tz` and spaced by `Tc`. AppKit
    /// lays the same characters out with the typeface's natural advances. Left alone the two
    /// disagree, which is what makes text reflow, the last character wrap to a second line, and the
    /// caret land beside the character that was clicked.
    ///
    /// Apply the PDF's explicit word and character spacing first. Only the difference between
    /// typefaces is spread over the run. Applying a big word gap to every letter is particularly
    /// conspicuous when editing the space between a slide bullet and its label.
    static func kernedAttributedString(
        text: String,
        attributes: [NSAttributedString.Key: Any],
        font: NSFont,
        run: PDFContentStreamEditor.InspectedTextRun,
        scale: CGFloat
    ) -> NSAttributedString {
        let base = NSMutableAttributedString(string: text, attributes: attributes)
        let source = text as NSString
        guard source.length > 0 else { return base }
        let pdfWidth = hypot(
            run.endBaselinePt.x - run.startBaselinePt.x,
            run.endBaselinePt.y - run.startBaselinePt.y
        ) * scale
        let naturalWidth = source.size(withAttributes: [.font: font]).width
        guard pdfWidth.isFinite, pdfWidth > 0.01, naturalWidth > 0.01 else { return base }

        let characterCount = text.count
        let spacingScale = scale * abs(run.horizScale)
        let charSpacing = run.charSpace * spacingScale
        let wordSpacing = run.wordSpace * spacingScale
        var local: [Int: CGFloat] = [:]
        if abs(wordSpacing) > 0.0001 {
            for index in 0..<source.length where source.character(at: index) == 32 {
                local[index] = wordSpacing
            }
        }
        if !run.adjustments.isEmpty {
            let space = (" " as NSString).size(withAttributes: [.font: font]).width
            for adjustment in run.adjustments where (0..<source.length).contains(adjustment.offset) {
                let index = source.rangeOfComposedCharacterSequence(at: adjustment.offset).location
                let delta = adjustment.points * scale
                if adjustment.replacesSpace {
                    local[index] = delta - space - charSpacing
                } else {
                    local[index, default: 0] += delta
                }
            }
        }

        let residual = pdfWidth - naturalWidth - charSpacing * CGFloat(characterCount)
            - local.values.reduce(0, +)
        let correction = characterCount > 1 ? residual / CGFloat(characterCount - 1) : 0
        guard abs(correction) < font.pointSize, charSpacing.isFinite else { return base }

        // TextKit enumerates attribute runs by UTF-16 range. Splitting a surrogate pair or
        // combining sequence here also splits it in the committed PDF's run enumeration.
        let last = source.rangeOfComposedCharacterSequence(at: source.length - 1)
        if last.location > 0, abs(charSpacing + correction) > 0.0001 {
            base.addAttribute(.kern, value: charSpacing + correction,
                              range: NSRange(location: 0, length: last.location))
        }
        if abs(charSpacing) > 0.0001 {
            base.addAttribute(.kern, value: charSpacing, range: last)
        }
        for (index, delta) in local where delta.isFinite {
            let range = source.rangeOfComposedCharacterSequence(at: index)
            let kern = charSpacing + delta + (range.location == last.location ? 0 : correction)
            base.addAttribute(.kern, value: kern, range: range)
        }
        return base
    }

    /// Rescales an attributed string for the current zoom.
    ///
    /// Scaling goes through the font's **own descriptor**, so the exact face already resolved is
    /// preserved at the new size. The previous version re-resolved every font through `makeFont`
    /// on each zoom change, which meant one substitution became permanent: a Palatino run that had
    /// fallen back to Helvetica could never recover, and a fractional size was re-derived from
    /// whatever AppKit reported rather than from what the PDF said.
    ///
    /// `.kern` is a length, so it scales with the size. Leaving it unscaled would make the
    /// width correction wrong at every zoom level except 100%.
    func scaledAttributedString(_ attr: NSAttributedString, scale: CGFloat) -> NSAttributedString {
        let clampedScale = max(0.1, scale)
        let mutable = NSMutableAttributedString(attributedString: attr)
        let fullRange = NSRange(location: 0, length: mutable.length)

        // Collect first, then apply: mutating inside `enumerateAttribute` can make it revisit a
        // range, and `.kern` is multiplicative, so a revisited range would be scaled twice.
        var fontUpdates: [(NSRange, NSFont)] = []
        var kernUpdates: [(NSRange, CGFloat)] = []
        var styleUpdates: [(NSRange, NSParagraphStyle)] = []

        mutable.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let targetSize = max(0.5, font.pointSize * clampedScale)
            // Keep the identical face: same descriptor, new size.
            let scaled = NSFont(descriptor: font.fontDescriptor, size: targetSize)
                ?? NSFont(name: font.fontName, size: targetSize)
                ?? font
            fontUpdates.append((range, scaled))
        }
        mutable.enumerateAttribute(.kern, in: fullRange, options: []) { value, range, _ in
            guard let kern = value as? CGFloat, kern != 0 else { return }
            kernUpdates.append((range, kern * clampedScale))
        }

        // A fixed line height is a length too, set to the paragraph's leading.
        mutable.enumerateAttribute(.paragraphStyle, in: fullRange, options: []) { value, range, _ in
            guard let style = value as? NSParagraphStyle,
                  style.minimumLineHeight > 0 || style.maximumLineHeight > 0,
                  let scaled = style.mutableCopy() as? NSMutableParagraphStyle else { return }
            scaled.minimumLineHeight = style.minimumLineHeight * clampedScale
            scaled.maximumLineHeight = style.maximumLineHeight * clampedScale
            styleUpdates.append((range, scaled))
        }

        for (range, font) in fontUpdates { mutable.addAttribute(.font, value: font, range: range) }
        for (range, kern) in kernUpdates { mutable.addAttribute(.kern, value: kern, range: range) }
        for (range, style) in styleUpdates { mutable.addAttribute(.paragraphStyle, value: style, range: range) }

        return mutable
    }

    /// Reads the exact visual lines, mixed bold/italic/color runs, and sub-pixel PDF page baseline coordinates
    /// directly from `InlinePDFTextView.layoutManager` so committed content-stream text matches what the user typed.
    func extractStyledTextRunsAndUnscaledAttr(
        from tv: InlinePDFTextView,
        on page: PDFPage
    ) -> (runs: [PDFStyledTextRun], unscaledAttr: NSAttributedString, pageBounds: CGRect, lineResults: [(text: String, runs: [PDFStyledTextRun])]) {
        guard let pdfView = pdfView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer,
              let storage = tv.textStorage else {
            return ([], NSAttributedString(), .zero, [])
        }
        lm.ensureLayout(for: tc)
        let scale = max(0.05, inlineEditingTextLayerAppliedScale)
        let unscaledAttr = scaledAttributedString(storage, scale: 1.0 / scale)

        let fullGlyphRange = lm.glyphRange(for: tc)
        var runs: [PDFStyledTextRun] = []
        // One entry per visual line, in order, so a paragraph edit can rewrite only the lines
        // that actually changed and leave the rest of the document untouched.
        var lineResults: [(text: String, runs: [PDFStyledTextRun])] = []
        let fullStr = storage.string as NSString

        if fullGlyphRange.length > 0 {
            // Successive line fragments can map back to overlapping character ranges: glyph-to-
            // character mapping is not a clean partition once kerning or ligatures are involved.
            // Taking each fragment's range as given would emit the shared characters twice, which
            // writes them into the document twice. Each fragment is clamped to start after the
            // last one actually consumed.
            var consumedUpTo = 0

            lm.enumerateLineFragments(forGlyphRange: fullGlyphRange) { lineRect, usedRect, _, lineGlyphRange, _ in
                let reported = lm.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
                guard reported.length > 0 else { return }

                let start = max(reported.location, consumedUpTo)
                let end = max(start, reported.upperBound)
                guard end > start, end <= fullStr.length else { return }
                let lineCharRange = NSRange(location: start, length: end - start)
                let isBidi = PDFFontEncoder.containsRTL(fullStr.substring(with: lineCharRange))
                consumedUpTo = end
                guard lineCharRange.length > 0 else { return }

                var lineRuns: [PDFStyledTextRun] = []
                var lineText = ""
                let firstGlyphLoc = lm.location(forGlyphAt: lineGlyphRange.location)
                let tvBaselineY = tv.textContainerOrigin.y + lineRect.origin.y + firstGlyphLoc.y

                storage.enumerateAttributes(in: lineCharRange, options: []) { attrs, runRange, _ in
                    var effectiveRange = runRange
                    while effectiveRange.length > 0 {
                        let lastCh = fullStr.character(at: effectiveRange.location + effectiveRange.length - 1)
                        if lastCh == 10 || lastCh == 13 {
                            effectiveRange.length -= 1
                        } else {
                            break
                        }
                    }
                    guard effectiveRange.length > 0 else { return }
                    let runText = fullStr.substring(with: effectiveRange)
                    guard !runText.isEmpty else { return }

                    let runGlyphRange = lm.glyphRange(forCharacterRange: effectiveRange, actualCharacterRange: nil)
                    guard runGlyphRange.length > 0 else { return }
                    let glyphOrigin = lm.location(forGlyphAt: runGlyphRange.location)
                    let tvRunX = tv.textContainerOrigin.x + (isBidi ? usedRect.minX : lineRect.origin.x + glyphOrigin.x)

                    let overlayPt = self.convert(NSPoint(x: tvRunX, y: tvBaselineY), from: tv)
                    let viewPt = pdfView.convert(overlayPt, from: self)
                    let pagePt = pdfView.convert(viewPt, to: page)

                    // Compute exact baseline direction vector in PDF page space so 90°/180°/270° rotated pages emit aligned `Tm`
                    let overlayPtNext = self.convert(NSPoint(x: tvRunX + 10.0, y: tvBaselineY), from: tv)
                    let viewPtNext = pdfView.convert(overlayPtNext, from: self)
                    let pagePtNext = pdfView.convert(viewPtNext, to: page)
                    let dx = pagePtNext.x - pagePt.x
                    let dy = pagePtNext.y - pagePt.y
                    let dirLen = hypot(dx, dy)
                    let cosA: CGFloat = dirLen > 1e-4 ? (dx / dirLen) : 1.0
                    let sinA: CGFloat = dirLen > 1e-4 ? (dy / dirLen) : 0.0

                    let runFont = (attrs[.font] as? NSFont) ?? PDFAnnotationEngine.makeFont(baseFont: nil, size: 14 * scale, isBold: false, isItalic: false)
                    let traits = NSFontManager.shared.traits(of: runFont)
                    let runColor = (attrs[.foregroundColor] as? NSColor) ?? .black
                    let familyName = runFont.familyName.flatMap { $0.hasPrefix(".") ? nil : $0 }

                    // Prefer what the PDF told us over what AppKit reports. The size especially:
                    // reading it back from `runFont.pointSize / scale` round-trips through
                    // AppKit and loses a fractional size like 15.984, while the identity
                    // attribute still holds the measured value. Where the user changed the font
                    // explicitly the attribute was cleared, so AppKit's view correctly wins.
                    let identity = storage.pdfFontIdentity(at: effectiveRange.location)
                    let textState = storage.pdfTextState(at: effectiveRange.location)
                        ?? PDFRunTextState.default
                    let colorSpec = storage.pdfColorSpec(at: effectiveRange.location)

                    runs.append(PDFStyledTextRun(
                        text: runText,
                        x: pagePt.x,
                        baselineY: pagePt.y,
                        fontSize: identity?.fontSize ?? max(6.0, runFont.pointSize / scale),
                        isBold: identity?.isBold ?? traits.contains(.boldFontMask),
                        isItalic: identity?.isItalic ?? traits.contains(.italicFontMask),
                        color: runColor,
                        fontName: isBidi ? identity?.shapingFontName ?? familyName : familyName,
                        cosAngle: cosA,
                        sinAngle: sinA,
                        resourceName: identity?.resourceName,
                        charSpace: textState.charSpace,
                        wordSpace: textState.wordSpace,
                        horizScale: textState.horizScale,
                        textRise: textState.textRise,
                        colorSpec: colorSpec
                    ))
                    lineRuns.append(runs[runs.count - 1])
                    lineText += runText
                }
                // Fallback, kerning and language changes split a TextKit line into
                // logical ranges. Shaping the pieces separately loses bidi context.
                // Leave incompatible styles split for the store to refuse.
                if isBidi, let first = lineRuns.first, lineRuns.allSatisfy({
                    $0.fontSize == first.fontSize && $0.isBold == first.isBold &&
                    $0.isItalic == first.isItalic && $0.color == first.color &&
                    $0.fontName == first.fontName && $0.canShapeBidiLine
                }) {
                    lineRuns = [PDFStyledTextRun(
                        text: lineText, x: first.x, baselineY: first.baselineY,
                        fontSize: first.fontSize, isBold: first.isBold, isItalic: first.isItalic,
                        color: first.color, fontName: first.fontName, cosAngle: first.cosAngle, sinAngle: first.sinAngle
                    )]
                }
                // One entry per visual line, so a paragraph edit can rewrite only the lines that
                // actually changed and leave the rest of the document's bytes alone.
                lineResults.append((text: lineText, runs: lineRuns))
            }
        }

        // Put each line back exactly where the document had it. The editor's baselines come from
        // AppKit laying the text out in whatever font it could find, which for a Type 3 or
        // substituted face is not the document's own; carried back through the zoom, that left
        // edited lines a few points above or below their neighbours. A line that has moved by more
        // than about half its size is genuinely somewhere else (a reflowed paragraph) and is left.
        lineResults = pinnedToOriginalBaselines(lineResults, on: page)
        runs = lineResults.flatMap(\.runs)

        let used = lm.usedRect(for: tc)
        let tvUsedRect = NSRect(
            x: tv.textContainerOrigin.x + used.origin.x,
            y: tv.textContainerOrigin.y + used.origin.y,
            width: max(12.0, used.width),
            height: max(10.0, used.height)
        )
        let overlayUsed = self.convert(tvUsedRect, from: tv)
        let viewUsed = pdfView.convert(overlayUsed, from: self)
        let pageUsed = pdfView.convert(viewUsed, to: page).standardized
        return (runs, unscaledAttr, pageUsed, lineResults)
    }

    /// Moves each edited line onto its original baseline, across the line only.
    ///
    /// The targets are the paragraph's own lines in order, or the session's anchor for a single
    /// line. Lines past the last target (typed past the end of the paragraph) follow the last
    /// correction, so the spacing between lines is kept.
    func pinnedToOriginalBaselines(
        _ lines: [(text: String, runs: [PDFStyledTextRun])],
        on page: PDFPage
    ) -> [(text: String, runs: [PDFStyledTextRun])] {
        var targets: [CGPoint] = []
        if let id = inlineEditingTextLayerID,
           let doc = pdfView?.document,
           case let pageIndex = doc.index(for: page), pageIndex != NSNotFound,
           let item = PDFImageLayerStore.store(for: doc)?.textItem(id: id, onPage: pageIndex),
           !item.wasMoved {
            for line in item.blockLines {
                guard let baseline = line.originalBaseline, !line.movedFromOriginal else { break }
                targets.append(baseline)
            }
        }
        if targets.isEmpty, let anchor = inlineEditingTextLayerAnchorBaselinePt {
            targets = [anchor]
        }
        guard !targets.isEmpty else { return lines }

        var carried = CGVector(dx: 0, dy: 0)
        return lines.enumerated().map { index, line in
            guard let first = line.runs.first else { return line }
            var shift = carried
            if index < targets.count {
                let target = targets[index]
                // Across the line: perpendicular to its own direction, so a rotated line is
                // corrected along the page axis it actually stacks on.
                let across = CGPoint(x: -first.sinAngle, y: first.cosAngle)
                let offset = (first.x - target.x) * across.x + (first.baselineY - target.y) * across.y
                if abs(offset) < 0.6 * max(1, first.fontSize) {
                    shift = CGVector(dx: -offset * across.x, dy: -offset * across.y)
                } else {
                    shift = CGVector(dx: 0, dy: 0)
                }
                carried = shift
            }
            guard abs(shift.dx) > 0.001 || abs(shift.dy) > 0.001 else { return line }
            return (text: line.text, runs: line.runs.map { $0.translatedBy(dx: shift.dx, dy: shift.dy) })
        }
    }

    func resizeTextLayerInlineEditorFrame(_ tv: InlinePDFTextView, on page: PDFPage) {
        guard let pdfView = pdfView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer,
              let storage = tv.textStorage else { return }
        let scale = max(0.05, pdfView.scaleFactor)
        let pageBounds = page.bounds(for: .mediaBox)
        let pageViewRect = pdfView.convert(pageBounds, from: page)
        let pageOverlayRect = self.convert(pageViewRect, from: pdfView)

        let padX = (tc.lineFragmentPadding) * 2.0 + 12.0 * scale

        let anchorOverlayX: CGFloat
        if let baselinePt = inlineEditingTextLayerAnchorBaselinePt {
            let bView = pdfView.convert(baselinePt, from: page)
            anchorOverlayX = self.convert(bView, from: pdfView).x
        } else {
            let aView = pdfView.convert(NSPoint(x: inlineEditingTextLayerAnchorMinX, y: inlineEditingTextLayerAnchorMaxY), from: page)
            anchorOverlayX = self.convert(aView, from: pdfView).x
        }
        let pageWidth = max(64.0 * scale, pageOverlayRect.maxX - anchorOverlayX - 8.0 * scale)
        let maxOverlayW = min(pageWidth, tv.widthBeforeFigure.map { $0 * scale } ?? pageWidth)

        // The text container determines both live typing and the visual lines sent to write-back.
        let firstFont: NSFont = (storage.length > 0 ? (storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) : nil)
            ?? (tv.typingAttributes[.font] as? NSFont)
            ?? tv.font
            ?? NSFont.systemFont(ofSize: 14 * scale)
        let measureAttr = storage.length > 0
            ? storage
            : NSAttributedString(string: "M", attributes: [.font: firstFont])
        let hasNewline = storage.string.contains("\n")
        let framesetter = CTFramesetterCreateWithAttributedString(measureAttr as CFAttributedString)
        let singleSuggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRangeMake(0, measureAttr.length),
            nil,
            CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            nil
        )
        let desiredW = hasNewline
            ? maxOverlayW
            : min(maxOverlayW, max(48.0 * scale, ceil(singleSuggested.width + padX)))

        tc.containerSize = NSSize(width: desiredW, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let desiredH = max(16.0 * scale, ceil(used.height + tv.textContainerInset.height * 2.0 + 2.0 * scale))

        // Compute NSLayoutManager's exact first-line baseline offset from top of `tv` (flipped coordinates)
        var tvFirstBaselineY = tv.textContainerInset.height + firstFont.ascender
        var tvFirstGlyphX = tc.lineFragmentPadding
        let glyphRange = lm.glyphRange(for: tc)
        if glyphRange.length > 0 {
            let firstLineRect = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
            let firstGlyphLoc = lm.location(forGlyphAt: 0)
            tvFirstBaselineY = tv.textContainerInset.height + firstLineRect.origin.y + firstGlyphLoc.y
            // In RTL the first logical glyph may be at the far right of the
            // line. Align the physical left edge with the scanned PDF origin.
            tvFirstGlyphX = PDFFontEncoder.containsRTL(storage.string)
                ? lm.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: nil).minX
                : firstLineRect.origin.x + firstGlyphLoc.x
        }

        if let baselinePt = inlineEditingTextLayerAnchorBaselinePt {
            // Exact zero-jump lock: place `tv` so `tvFirstBaselineY` lands directly on the PDF baseline in overlay space
            let baseViewPt = pdfView.convert(baselinePt, from: page)
            let baseOverlayPt = self.convert(baseViewPt, from: pdfView)
            let frameX = baseOverlayPt.x - tvFirstGlyphX
            let frameY = baseOverlayPt.y + tvFirstBaselineY - desiredH
            tv.frame = NSRect(x: frameX, y: frameY, width: desiredW, height: desiredH)
        } else {
            let anchorViewPt = pdfView.convert(NSPoint(x: inlineEditingTextLayerAnchorMinX, y: inlineEditingTextLayerAnchorMaxY), from: page)
            let anchorOverlayPt = self.convert(anchorViewPt, from: pdfView)
            let frameX = anchorOverlayPt.x - tvFirstGlyphX
            let frameY = anchorOverlayPt.y + tv.textContainerInset.height - desiredH
            tv.frame = NSRect(x: frameX, y: frameY, width: desiredW, height: desiredH)
        }
    }

    public func beginInPlaceEditingOfPDFText(
        rect pdfRect: CGRect,
        text: String,
        on page: PDFPage,
        clickPointInOverlay: NSPoint? = nil,
        preselectSubstring: String? = nil,
        selection: PDFSelection? = nil
    ) {
        guard let pdfView = pdfView, let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return }

        // Refuse to open a caret in text the engine cannot read back: an unmapped subset, a symbol
        // font, a Type 3 glyph with no procedure, or an invisible OCR layer. Mangling text we
        // cannot read is worse than declining to edit it.
        if let probe = clickPointInOverlay {
            let inPdf = self.convert(probe, to: pdfView)
            let pagePoint = pdfView.convert(inPdf, to: page)
            let midEditable = isEditableTextPoint(CGPoint(x: pdfRect.midX, y: pdfRect.midY), on: page)
            let hasVisibleSelection = selection != nil
                || !(page.selection(for: pdfRect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            guard isEditableTextPoint(pagePoint, on: page) || midEditable || hasVisibleSelection else { return }
        }

        if inlineTextView != nil {
            endInlineEditing(commit: true)
        }
        clearImageSelection()
        selectedTextAnnotation = nil
        selectedTextAnnotationPage = nil
        clearTextLayerSelection()

        let store = PDFImageLayerStore.configureDocument(doc)

        // Edit the whole paragraph when the click is clearly inside one, so the caret can move
        // between its lines, selection can span them and Return works — the things that make this
        // feel like editing a document rather than editing one line at a time. A paragraph of one
        // line behaves exactly as before.
        func declineUnverifiedEdit() {
            activeTextBlock = nil
            activeTextBlockPage = nil
            if PDFFontEncoder.containsRTL(text) {
                pdfView.onCustomToast?("Can’t preserve this line’s text order or formatting. Use Add Text to make a note.")
            } else {
                pdfView.onCustomToast?("Can’t read this font reliably. Use Add Text to make a note.")
            }
        }
        var blockLines: [TextLayerItem.BlockLine] = []
        var editRect = pdfRect
        var blockAttributed: NSAttributedString?
        var blockAnchor: CGPoint?
        var blockBackground: NSColor?
        var blockIsJustified = false
        var blockMeasure: CGFloat = 0

        if let probe = clickPointInOverlay {
            let inPdf = self.convert(probe, to: pdfView)
            let pagePoint = pdfView.convert(inPdf, to: page)
            if let block = textBlock(at: pagePoint, on: page), !block.isSingleLine {
                let combined = NSMutableAttributedString()
                var lines: [TextLayerItem.BlockLine] = []
                var anchor: CGPoint?
                var background: NSColor?

                for (index, line) in block.lines.enumerated() {
                    // Each line is read at its own middle, so a PDFKit line that happens to take in
                    // a sliver of the next still yields just this one.
                    guard let piece = extractNormalizedRichText(
                        on: page, in: line.rect, fallbackText: line.text, explicitSelection: nil,
                        focusPoint: CGPoint(x: line.rect.midX, y: line.rect.midY)
                    ) else { declineUnverifiedEdit(); return }
                    if index > 0 { combined.append(NSAttributedString(string: "\n")) }
                    combined.append(piece.attributed)
                    if anchor == nil { anchor = piece.anchorBaselinePt }
                    if background == nil { background = piece.backgroundColor }
                    var blockLine = TextLayerItem.BlockLine(
                        originalRect: piece.exactRect,
                        originalText: piece.attributed.string,
                        text: piece.attributed.string,
                        runs: []
                    )
                    blockLine.originalBaseline = piece.anchorBaselinePt
                    lines.append(blockLine)
                }

                if combined.length > 0, let leading = block.leading, leading > 1 {
                    // Lay the editor out at the paragraph's own line spacing, so a line typed
                    // into sits where it will be saved and the lines below don't drift.
                    let style = NSMutableParagraphStyle()
                    style.minimumLineHeight = leading
                    style.maximumLineHeight = leading
                    combined.addAttribute(
                        .paragraphStyle, value: style,
                        range: NSRange(location: 0, length: combined.length)
                    )
                }
                if combined.length > 0 {
                    blockLines = lines
                    editRect = block.rect
                    blockAttributed = combined
                    blockAnchor = anchor
                    blockBackground = background
                    blockIsJustified = block.isJustified
                    blockMeasure = block.measure
                    activeTextBlock = block
                    activeTextBlockPage = page
                }
            }
        }

        // The click, in page space: it decides which line of a larger rectangle is meant.
        let clickPagePoint: CGPoint? = clickPointInOverlay.map { probe in
            pdfView.convert(self.convert(probe, to: pdfView), to: page)
        }
        guard let extracted = blockAttributed.map({
            (attributed: $0, exactRect: editRect, backgroundColor: blockBackground ?? .white, anchorBaselinePt: blockAnchor)
        }) ?? extractNormalizedRichText(
            on: page, in: pdfRect, fallbackText: text, explicitSelection: selection, focusPoint: clickPagePoint
        ) else { declineUnverifiedEdit(); return }

        guard let item = store.beginTextEdit(
            forOriginalRect: extracted.exactRect,
            attributedText: extracted.attributed,
            on: page,
            sampledBackgroundColor: extracted.backgroundColor,
            blockLines: blockLines,
            blockIsJustified: blockIsJustified,
            blockMeasure: blockMeasure
        ) else {
            if let reason = store.lastTextEditRefusal {
                pdfView.onCustomToast?("Can't edit this text in place: \(reason)")
            }
            activeTextBlock = nil
            activeTextBlockPage = nil
            return
        }

        pdfView.invalidateRenderedPage(at: pageIndex)
        invalidateLoupeCache()
        startInlineEditing(
            forTextLayerItem: item,
            on: page,
            clickPointInOverlay: clickPointInOverlay,
            preselectSubstring: preselectSubstring,
            anchorBaselinePt: extracted.anchorBaselinePt
        )
    }

    public func startInlineEditing(
        forTextLayerItem item: TextLayerItem,
        on page: PDFPage,
        clickPointInOverlay: NSPoint? = nil,
        preselectSubstring: String? = nil,
        anchorBaselinePt: CGPoint? = nil
    ) {
        if inlineTextView != nil {
            endInlineEditing(commit: true)
        }
        guard let pdfView = pdfView, let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return }

        clearImageSelection()
        selectedTextAnnotation = nil
        selectedTextAnnotationPage = nil
        selectedTextLayerItemID = item.id
        selectedTextLayerPage = page

        let store = PDFImageLayerStore.configureDocument(doc)
        let activeItem: TextLayerItem
        if !item.hiddenDuringEdit {
            activeItem = store.beginReeditingTextItem(id: item.id, onPage: pageIndex) ?? item
            pdfView.invalidateRenderedPage(at: pageIndex)
        } else {
            activeItem = item
        }

        inlineEditingAnnotation = nil
        inlineEditingTextLayerID = activeItem.id
        inlineEditingPage = page
        inlineEditingTextLayerAnchorMinX = activeItem.rect.minX
        inlineEditingTextLayerAnchorMaxY = activeItem.rect.maxY
        if let anchorBaselinePt {
            inlineEditingTextLayerAnchorBaselinePt = anchorBaselinePt
        } else if let firstRun = activeItem.runs.first {
            inlineEditingTextLayerAnchorBaselinePt = CGPoint(x: firstRun.x, y: firstRun.baselineY)
        } else if activeItem.attributedText.length > 0,
                  let f = activeItem.attributedText.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            inlineEditingTextLayerAnchorBaselinePt = CGPoint(x: activeItem.rect.minX, y: activeItem.rect.maxY - f.ascender)
        } else {
            inlineEditingTextLayerAnchorBaselinePt = nil
        }

        let scale = max(0.05, pdfView.scaleFactor)
        inlineEditingTextLayerAppliedScale = scale

        let viewRect = pdfView.convert(activeItem.rect, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView)
        let tv = InlinePDFTextView(frame: overlayRect)
        tv.delegate = self
        tv.isRichText = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.placeholderText = ""
        tv.applyZoomScale(scale)

        // Use the visible page orientation so this also works on quarter-turned slides.
        // Consider only figures alongside the source line or paragraph. A full-page
        // background or an intentionally superimposed label must remain editable.
        if let ink = NativePDFExtractor.shared.scanPageInk(on: page) {
            let originX = inlineEditingTextLayerAnchorBaselinePt.map {
                self.convert(pdfView.convert($0, from: page), from: pdfView).x
            } ?? overlayRect.minX
            let source = overlayRect.standardized
            let obstacles = ink.images.compactMap { image -> CGFloat? in
                let figure = self.convert(pdfView.convert(image.rect, from: page), from: pdfView).standardized
                let overlap = min(source.maxY, figure.maxY) - max(source.minY, figure.minY)
                guard figure.minX >= source.maxX - 0.5 * scale,
                      figure.width >= 8 * scale, figure.height >= 8 * scale,
                      overlap >= min(3 * scale, source.height * 0.5) else { return nil }
                let width = (figure.minX - originX) / scale
                guard width >= 12 else { return nil }
                // Leave enough room for the original line as well as TextKit's two insets.
                let originalWidth = (source.maxX - originX + 2 * (tv.textContainer?.lineFragmentPadding ?? 0)) / scale
                return max(originalWidth, width - 4)
            }
            tv.widthBeforeFigure = obstacles.min()
        }

        let scaledAttr = scaledAttributedString(activeItem.attributedText, scale: scale)
        tv.textStorage?.setAttributedString(scaledAttr)
        if let metrics = PDFContentStreamEditor.documentCache(for: doc).fontMetrics(for: pageIndex) {
            scaledAttr.enumerateAttribute(.font, in: NSRange(location: 0, length: scaledAttr.length)) { value, range, _ in
                guard let font = value as? NSFont,
                      tv.typingFaces[font.fontName] == nil,
                      let name = scaledAttr.pdfFontIdentity(at: range.location)?.resourceName,
                      let source = metrics[name], source.embeddedProgram.descriptor != nil,
                      let face = PDFFontResolver.matchedFontDescriptor(for: source.traits, size: font.pointSize)
                else { return }
                tv.typingFaces[font.fontName] = face
            }
        }
        if scaledAttr.length > 0 {
            // Preserve per-run mixed fonts & colors across `textStorage`!
            // NEVER assign `tv.font` or `tv.textColor` here (AppKit overwrites the entire textStorage!).
            let firstAttrs = scaledAttr.attributes(at: 0, effectiveRange: nil)
            var typing = firstAttrs
            // The width correction belongs to the original characters only. Inherited by new typing it
            // would make each new character carry the previous one's compensation.
            typing.removeValue(forKey: .kern)
            tv.typingAttributes = typing
            if let c = firstAttrs[.foregroundColor] as? NSColor {
                tv.insertionPointColor = c
            }
        }
        tv.onCommit = { [weak self] in
            self?.endInlineEditing(commit: true)
        }
        tv.onCancel = { [weak self] in
            self?.endInlineEditing(commit: false)
        }
        tv.onEscape = { [weak self] in
            self?.endInlineEditing(commit: false)
        }
        tv.onFormatShortcut = { [weak self] cmd in
            self?.applyRichFormatShortcut(cmd)
        }
        tv.onExitEdge = { [weak self] exit, column in
            self?.navigateOutOfActiveBlock(exit, columnOffset: column) ?? false
        }
        tv.undoPastSession = { [weak self] in self?.undoPastInlineSession() ?? false }
        tv.redoPastSession = { [weak self] in self?.redoPastInlineSession() ?? false }
        tv.canUndoPastSession = { [weak self] in self?.canUndoPastInlineSession() ?? false }
        tv.canRedoPastSession = { [weak self] in self?.canRedoPastInlineSession() ?? false }
        didModifyTextDuringSession = false

        self.addSubview(tv)
        self.inlineTextView = tv
        resizeTextLayerInlineEditorFrame(tv, on: page)
        pdfView.onInlineTextEditingChanged?(true)

        let textLength = (tv.string as NSString).length
        let initialSelection: NSRange
        if let needle = preselectSubstring, !needle.isEmpty {
            let found = (tv.string as NSString).range(of: needle)
            if found.location != NSNotFound {
                initialSelection = found
            } else {
                initialSelection = NSRange(location: textLength, length: 0)
            }
        } else if let clickPt = clickPointInOverlay, textLength > 0 {
            let localPt = tv.convert(clickPt, from: self)
            let charIdx = min(textLength, max(0, tv.characterIndexForInsertion(at: localPt)))
            initialSelection = NSRange(location: charIdx, length: 0)
        } else {
            initialSelection = NSRange(location: textLength, length: 0)
        }

        self.window?.makeFirstResponder(tv)
        tv.setSelectedRange(initialSelection)
        DispatchQueue.main.async { [weak self, weak tv] in
            guard let tv = tv, self?.inlineTextView === tv else { return }
            if self?.window?.firstResponder !== tv {
                self?.window?.makeFirstResponder(tv)
                tv.setSelectedRange(initialSelection)
            }
        }
        self.repaintWithHotspots()
    }

    func applyRichFormatShortcut(_ cmd: InlinePDFTextView.FormatShortcut) {
        guard let tv = inlineTextView, let storage = tv.textStorage else { return }
        let scale = max(0.05, inlineEditingTextLayerAppliedScale)
        let sel = tv.selectedRange()
        let targetRange = (sel.length > 0) ? sel : NSRange(location: 0, length: storage.length)
        guard targetRange.length > 0 else { return }

        let refFont = (storage.attribute(.font, at: targetRange.location, effectiveRange: nil) as? NSFont)
            ?? (tv.typingAttributes[.font] as? NSFont)
            ?? tv.font
            ?? PDFAnnotationEngine.makeFont(baseFont: nil, size: 14 * scale, isBold: false, isItalic: false)
        let refTraits = NSFontManager.shared.traits(of: refFont)
        let toggleBoldTo = !refTraits.contains(.boldFontMask)
        let toggleItalicTo = !refTraits.contains(.italicFontMask)

        storage.beginEditing()
        storage.enumerateAttribute(.font, in: targetRange, options: []) { val, range, _ in
            let f = (val as? NSFont) ?? refFont
            let t = NSFontManager.shared.traits(of: f)
            var bold = t.contains(.boldFontMask)
            var italic = t.contains(.italicFontMask)
            var ptSize = f.pointSize / scale
            switch cmd {
            case .bold: bold = toggleBoldTo
            case .italic: italic = toggleItalicTo
            case .increaseSize: ptSize = min(96.0, ptSize + 2.0)
            case .decreaseSize: ptSize = max(6.0, ptSize - 2.0)
            }
            let updated = PDFAnnotationEngine.makeFont(baseFont: f, size: ptSize * scale, isBold: bold, isItalic: italic)
            storage.addAttribute(.font, value: updated, range: range)

            // The user has chosen a font explicitly, so the run no longer claims to be the
            // document's own. Dropping the identity makes their choice win over re-using the
            // original resource, and clears the width correction that belonged to the old face.
            storage.clearPDFFontIdentity(in: range)
            storage.removeAttribute(.kern, range: range)
        }
        storage.endEditing()
        didModifyTextDuringSession = true
        if sel.length == 0 || targetRange.location == 0 {
            var updatedTyping = tv.typingAttributes
            if let nextFont = storage.attribute(.font, at: targetRange.location, effectiveRange: nil) as? NSFont {
                updatedTyping[.font] = nextFont
            }
            updatedTyping.removeValue(forKey: .kern)
            updatedTyping.removeValue(forKey: .pdfFontIdentity)
            tv.typingAttributes = updatedTyping
        }
        if let page = inlineEditingPage {
            resizeTextLayerInlineEditorFrame(tv, on: page)
        }
        self.repaintWithHotspots()
    }

    public func startInlineEditing(
        for original: PDFAnnotation,
        on page: PDFPage,
        clickPointInOverlay: NSPoint? = nil,
        selectAllOnOpen: Bool = false
    ) {
        if inlineTextView != nil {
            endInlineEditing(commit: true)
        }
        
        guard let pdfView = pdfView else { return }
        clearTextLayerSelection()
        inlineEditingTextLayerID = nil
        didModifyTextDuringSession = false
        let annotation: PDFAnnotation
        if original.type == "FreeText", !(original is NativeFreeTextAnnotation), original.page === page,
           original.hasAppearanceStream || (original.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Never type into the imported appearance. PDFKit normally draws
            // it, so substitute a native draft for just the editing session.
            annotation = PDFAnnotationEngine.shared.editableTextBox(from: original)
            importedTextBoxDuringEdit = original
            PDFDocumentSaver.setAnnotationOrder(page.annotations.map { $0 === original ? annotation : $0 }, on: page)
            pdfView.forceRedrawAnnotations()
        } else {
            annotation = original
            importedTextBoxDuringEdit = nil
        }
        inlineEditingAnnotation = annotation
        inlineEditingPage = page
        inlineFreeTextOriginalContents = annotation.contents ?? ""
        inlineFreeTextOriginalBounds = annotation.bounds
        selectedTextAnnotation = annotation
        selectedTextAnnotationPage = page
        
        let viewRect = pdfView.convert(annotation.bounds, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView)
        
        let tv = InlinePDFTextView(frame: overlayRect)
        tv.delegate = self
        
        let baseFont = annotation.font ?? NSFont.systemFont(ofSize: 14)
        let scale = pdfView.scaleFactor
        let scaledFont = PDFAnnotationEngine.makeFont(
            baseFont: nil,
            size: baseFont.pointSize * scale,
            isBold: baseFont.fontDescriptor.symbolicTraits.contains(.bold),
            isItalic: baseFont.fontDescriptor.symbolicTraits.contains(.italic)
        )
        tv.applyZoomScale(scale)
        tv.font = scaledFont
        tv.textColor = annotation.fontColor ?? NSColor.black
        tv.insertionPointColor = annotation.fontColor ?? NSColor.controlAccentColor
        tv.alignment = annotation.alignment
        tv.string = annotation.contents ?? ""
        if let native = annotation as? NativeFreeTextAnnotation,
           native.hasBackgroundFill,
           native.customBackgroundColor.alphaComponent > 0.05 {
            tv.drawsBackground = true
            tv.backgroundColor = native.customBackgroundColor
        } else {
            tv.drawsBackground = false
            tv.backgroundColor = .clear
        }
        tv.onCancel = { [weak self] in
            self?.endInlineEditing(commit: false)
        }
        tv.onEscape = { [weak self] in
            self?.endInlineEditing(commit: false)
        }
        tv.undoPastSession = { [weak self] in self?.undoPastInlineSession() ?? false }
        tv.redoPastSession = { [weak self] in self?.redoPastInlineSession() ?? false }
        tv.canUndoPastSession = { [weak self] in self?.canUndoPastInlineSession() ?? false }
        tv.canRedoPastSession = { [weak self] in self?.canRedoPastInlineSession() ?? false }
        tv.onFormatShortcut = { [weak self] cmd in
            guard let self = self, let ann = self.inlineEditingAnnotation else { return }
            let curFont = ann.font ?? NSFont.systemFont(ofSize: 14)
            let traits = NSFontManager.shared.traits(of: curFont)
            switch cmd {
            case .bold:
                self.updateSelectedTextFormatting(isBold: !traits.contains(.boldFontMask))
            case .italic:
                self.updateSelectedTextFormatting(isItalic: !traits.contains(.italicFontMask))
            case .increaseSize:
                self.updateSelectedTextFormatting(fontSize: min(96.0, curFont.pointSize + 2.0))
            case .decreaseSize:
                self.updateSelectedTextFormatting(fontSize: max(8.0, curFont.pointSize - 2.0))
            }
        }
        
        self.addSubview(tv)
        self.inlineTextView = tv
        pdfView.onInlineTextEditingChanged?(true)
        if let tc = tv.textContainer {
            tv.layoutManager?.ensureLayout(for: tc)
        }

        // Compute natural caret placement: exact clicked character (within or after text), or end of text.
        // Only select all if explicitly requested or editing an untouched legacy "Text" box.
        let textLength = (tv.string as NSString).length
        let initialSelection: NSRange
        if selectAllOnOpen || tv.string == "Text" {
            initialSelection = NSRange(location: 0, length: textLength)
        } else if let clickPt = clickPointInOverlay, textLength > 0 {
            let localPt = tv.convert(clickPt, from: self)
            let charIdx = min(textLength, max(0, tv.characterIndexForInsertion(at: localPt)))
            initialSelection = NSRange(location: charIdx, length: 0)
        } else {
            initialSelection = NSRange(location: textLength, length: 0)
        }

        self.window?.makeFirstResponder(tv)
        tv.setSelectedRange(initialSelection)
        DispatchQueue.main.async { [weak self, weak tv] in
            guard let tv = tv, self?.inlineTextView === tv else { return }
            if self?.window?.firstResponder !== tv {
                self?.window?.makeFirstResponder(tv)
                tv.setSelectedRange(initialSelection)
            }
        }
        
        let record = recordFor(annotation: annotation, on: page)
        pdfView.onTextAnnotationSelected?(record)
        self.repaintWithHotspots()
    }
    
    public func endInlineEditing(commit: Bool) {
        guard let tv = inlineTextView,
              let page = inlineEditingPage,
              let pdfView = pdfView else { return }

        // Branch 1: Real Content-Stream PDF Text Layer Edit (Zero White Box!)
        if let textItemID = inlineEditingTextLayerID {
            let trimmed = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let extracted = extractStyledTextRunsAndUnscaledAttr(from: tv, on: page)
            // Before this view goes away, make sure nothing on a longer-lived undo stack still
            // points at it.
            tv.detachFromUndoStacks(documentUndoManager: self.window?.undoManager)
            tv.removeFromSuperview()
            self.inlineTextView = nil
            self.inlineEditingTextLayerID = nil
            self.inlineEditingTextLayerAnchorBaselinePt = nil
            self.inlineEditingPage = nil
            pdfView.onInlineTextEditingChanged?(false)

            if let doc = pdfView.document {
                let pageIndex = doc.index(for: page)
                if pageIndex != NSNotFound,
                   let store = PDFImageLayerStore.store(for: doc),
                   let existing = store.textItem(id: textItemID, onPage: pageIndex) {
                    // Whether anything was typed is known exactly; comparing attributed strings is
                    // not enough on its own, because scaling to the zoom and back, or AppKit
                    // normalising a font it substituted, makes an untouched line compare unequal.
                    // Clicking into text and out again must never rewrite a byte of it.
                    let isUnchanged = !commit
                        || !didModifyTextDuringSession
                        || (extracted.unscaledAttr.isEqual(to: existing.attributedText) && trimmed == existing.attributedText.string.trimmingCharacters(in: .whitespacesAndNewlines))
                    let undoManager = self.window?.undoManager
                    if isUnchanged {
                        // Nothing to record: the page is put back exactly as it was.
                        store.cancelOrRestoreUnchangedTextEdit(id: textItemID, onPage: pageIndex)
                    } else if trimmed.isEmpty {
                        let outcome = store.commitTextEdit(
                            id: textItemID,
                            onPage: pageIndex,
                            attributedText: NSAttributedString(),
                            runs: [],
                            newRect: existing.rect,
                            isDeleted: true,
                            undoManager: undoManager,
                            willRegisterUndo: { [weak self] in self?.openTextEditingUndoGroupIfNeeded() }
                        )
                        if case .refused(let reason) = outcome {
                            store.cancelOrRestoreUnchangedTextEdit(id: textItemID, onPage: pageIndex)
                            pdfView.onCustomToast?("Couldn't delete this text: \(reason)")
                        }
                    } else {
                        let finalBounds = (!extracted.pageBounds.isNull && extracted.pageBounds.width > 1 && extracted.pageBounds.height > 1)
                            ? extracted.pageBounds
                            : existing.rect
                        let outcome = store.commitTextEdit(
                            id: textItemID,
                            onPage: pageIndex,
                            attributedText: extracted.unscaledAttr,
                            runs: extracted.runs,
                            newRect: finalBounds,
                            isDeleted: false,
                            lineResults: extracted.lineResults,
                            undoManager: undoManager,
                            willRegisterUndo: { [weak self] in self?.openTextEditingUndoGroupIfNeeded() }
                        )
                        if case .refused(let reason) = outcome {
                            offerCoverAndRetype(
                                reason: reason,
                                itemID: textItemID,
                                page: page,
                                pageIndex: pageIndex,
                                attributedText: extracted.unscaledAttr,
                                runs: extracted.runs,
                                lineResults: extracted.lineResults,
                                newRect: finalBounds
                            )
                        }
                    }
                    pdfView.invalidateRenderedPage(at: pageIndex)
                }
            }
            // One editing session is one undoable action. The group is opened around the commit
            // itself rather than on the first keystroke: typing has its own private stack now, so
            // there is nothing earlier for a group to hold, and opening one for a session that
            // turns out to commit nothing would leave an empty step on the document's stack.
            closeTextEditingUndoGroup()
            didModifyTextDuringSession = false

            clearTextLayerSelection()
            invalidateLoupeCache()
            // Kept across a block-to-block hop: the next paragraph is about to be opened from the
            // same cached page model, and re-deriving it per keystroke of travel is wasted work.
            if !isNavigatingBetweenBlocks {
                activeTextBlock = nil
                activeTextBlockPage = nil
                cachedPageBlocks = nil
            }
            self.repaintWithHotspots()
            return
        }

        // Branch 2: Student FreeText Annotation
        guard let ann = inlineEditingAnnotation else {
            closeTextEditingUndoGroup()
            return
        }
        let trimmed = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
        tv.detachFromUndoStacks(documentUndoManager: self.window?.undoManager)
        tv.removeFromSuperview()
        self.inlineTextView = nil
        self.inlineEditingAnnotation = nil
        self.inlineEditingPage = nil
        pdfView.onInlineTextEditingChanged?(false)

        let original = importedTextBoxDuringEdit
        importedTextBoxDuringEdit = nil
        if let original, !commit || (!didModifyTextDuringSession && tv.string == inlineFreeTextOriginalContents) {
            PDFDocumentSaver.setAnnotationOrder(page.annotations.map { $0 === ann ? original : $0 }, on: page)
            selectedTextAnnotation = original
            selectedTextAnnotationPage = page
            pdfView.onTextAnnotationSelected?(recordFor(annotation: original, on: page))
            closeTextEditingUndoGroup()
            didModifyTextDuringSession = false
            pdfView.forceRedrawAnnotations()
            repaintWithHotspots()
            return
        }
        
        if commit && !trimmed.isEmpty {
            let previousContents = inlineFreeTextOriginalContents
            ann.contents = tv.string
            if let original {
                registerTextBoxReplacementUndo(ann, on: page, restoring: original)
            } else if previousContents != tv.string, !previousContents.isEmpty {
                registerTextBoxContentsUndo(ann, on: page, restoring: previousContents, replacing: tv.string)
            }
            selectedTextAnnotation = ann
            selectedTextAnnotationPage = page
            
            let record = recordFor(annotation: ann, on: page)
            pdfView.onTextAnnotationSelected?(record)
            pdfView.onAnnotationAdded?(record)
        } else if !commit {
            if inlineFreeTextOriginalContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                page.removeAnnotation(ann)
                self.window?.undoManager?.removeAllActions(withTarget: ann)
                selectedTextAnnotation = nil
                selectedTextAnnotationPage = nil
                pdfView.onTextAnnotationDeselected?()
            } else {
                ann.contents = inlineFreeTextOriginalContents
                ann.bounds = inlineFreeTextOriginalBounds
                page.removeAnnotation(ann)
                page.addAnnotation(ann)
                selectedTextAnnotation = ann
                selectedTextAnnotationPage = page
                let record = recordFor(annotation: ann, on: page)
                pdfView.onTextAnnotationSelected?(record)
            }
        } else if trimmed.isEmpty {
            if let original {
                // Deleting all text in an imported draft should undo to the
                // full original, including its appearance and stacking order.
                PDFDocumentSaver.setAnnotationOrder(page.annotations.map { $0 === ann ? original : $0 }, on: page)
                PDFAnnotationEngine.shared.removeAnnotation(original, from: page, undoManager: window?.undoManager)
            } else {
                page.removeAnnotation(ann)
                // A newly created empty box has no useful addition to undo.
                self.window?.undoManager?.removeAllActions(withTarget: ann)
            }
            selectedTextAnnotation = nil
            selectedTextAnnotationPage = nil
            pdfView.onTextAnnotationDeselected?()
        }
        
        closeTextEditingUndoGroup()
        didModifyTextDuringSession = false
        pdfView.forceRedrawAnnotations()
        self.repaintWithHotspots()
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
    }
    
    /// Called when an edit would not read back correctly in the document's own font.
    ///
    /// Nothing has changed at this point: the store refused the commit and the original line is
    /// still hidden, waiting on this decision. The person is told why and offered Cover & Retype,
    /// which paints the line's background colour over the original and draws their text on top.
    /// It looks the same, but it is an overlay rather than the PDF's own text, so it is offered,
    /// never imposed — and never over a figure, where the patch would show.
    static let alwaysCoverAndRetypeKey = "ExtractInteract.alwaysCoverAndRetype"

    func offerCoverAndRetype(
        reason: String,
        itemID: UUID,
        page: PDFPage,
        pageIndex: Int,
        attributedText: NSAttributedString,
        runs: [PDFStyledTextRun],
        lineResults: [(text: String, runs: [PDFStyledTextRun])] = [],
        newRect: CGRect
    ) {
        guard let pdfView = pdfView,
              let doc = pdfView.document,
              let store = PDFImageLayerStore.store(for: doc),
              let item = store.textItem(id: itemID, onPage: pageIndex) else { return }

        func restore(_ message: String) {
            store.cancelOrRestoreUnchangedTextEdit(id: itemID, onPage: pageIndex)
            pdfView.invalidateRenderedPage(at: pageIndex)
            pdfView.onCustomToast?(message)
            repaintWithHotspots()
        }

        func commitCoverAndRetype(_ cover: CGRect) {
            let outcome = store.commitTextEdit(
                id: itemID,
                onPage: pageIndex,
                attributedText: attributedText,
                runs: runs,
                newRect: newRect,
                isDeleted: false,
                lineResults: lineResults,
                coverRect: cover,
                undoManager: self.window?.undoManager,
                willRegisterUndo: { [weak self] in self?.openTextEditingUndoGroupIfNeeded() }
            )
            self.closeTextEditingUndoGroup()
            if case .refused(let second) = outcome {
                restore("Couldn't change this text: \(second)")
                return
            }
            pdfView.invalidateRenderedPage(at: pageIndex)
            self.repaintWithHotspots()
        }

        func reopenKeepEditing() {
            startInlineEditing(forTextLayerItem: item, on: page, clickPointInOverlay: nil)
            if let tv = inlineTextView {
                let scale = max(0.05, pdfView.scaleFactor)
                let scaled = scaledAttributedString(attributedText, scale: scale)
                tv.textStorage?.setAttributedString(scaled)
                didModifyTextDuringSession = true
                resizeTextLayerInlineEditorFrame(tv, on: page)
                tv.setSelectedRange(NSRange(location: scaled.length, length: 0))
            }
        }

        // Cover uses the same writer. It cannot supply a missing outline or
        // resolve a collision, even if the user previously chose "always cover".
        let title: String?
        switch reason {
        case PDFContentStreamEditor.TextEditVerdict.glyphExplanation:
            title = "This edit contains unsupported characters"
        case PDFContentStreamEditor.TextEditVerdict.bidiStyleExplanation:
            title = "This line has incompatible formatting"
        case PDFContentStreamEditor.TextEditVerdict.neighborExplanation:
            title = "This edit needs more room"
        default:
            title = nil
        }
        if let title {
            guard let window = self.window else {
                restore(reason)
                return
            }
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = reason
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Discard")
            isPresentingTextRefusalSheet = true
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                self.isPresentingTextRefusalSheet = false
                if response == .alertFirstButtonReturn {
                    reopenKeepEditing()
                } else {
                    restore("Edit cancelled. The original text is unchanged.")
                }
            }
            return
        }

        // The patch covers exactly the lines that were there, with a point to spare for accents
        // and descenders, and nothing more.
        let lineRects = item.blockLines.map(\.originalRect).filter { $0.width > 0.5 && $0.height > 0.5 }
        let original = lineRects.isEmpty ? item.baselineRect : lineRects.dropFirst().reduce(lineRects[0]) { $0.union($1) }
        guard original.width > 0.5, original.height > 0.5 else {
            restore("Couldn't change this text: \(reason)")
            return
        }
        let cover = original.insetBy(dx: -1, dy: -1)
        if let ink = NativePDFExtractor.shared.scanPageInk(on: page),
           ink.images.contains(where: { image in
               let overlap = image.rect.intersection(cover)
               return !overlap.isNull && overlap.width > 1 && overlap.height > 1
           }) {
            restore("Couldn't change this text: \(reason) It also overlaps a figure, so it can't be covered.")
            return
        }
        if UserDefaults.standard.bool(forKey: Self.alwaysCoverAndRetypeKey) {
            commitCoverAndRetype(cover)
            return
        }
        guard let window = self.window else {
            restore("Couldn't change this text: \(reason)")
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "This line can't be rewritten in the document's own font"
        alert.informativeText = """
        \(reason)

        Cover & Retype paints over the original line in its background colour and draws your \
        text on top. Choose Keep Editing to replace the unsupported characters instead.
        """
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Always use Cover & Retype when a font subset is missing glyphs"
        alert.addButton(withTitle: "Cover & Retype")
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard")

        isPresentingTextRefusalSheet = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.isPresentingTextRefusalSheet = false
            switch response {
            case .alertFirstButtonReturn:
                if alert.suppressionButton?.state == .on {
                    UserDefaults.standard.set(true, forKey: Self.alwaysCoverAndRetypeKey)
                }
                commitCoverAndRetype(cover)
            case .alertSecondButtonReturn:
                reopenKeepEditing()
            default:
                restore("Edit cancelled. The original text is unchanged.")
            }
        }
    }

    /// Undo an imported edit by restoring the full object including its custom appearance.
    private func registerTextBoxReplacementUndo(_ current: PDFAnnotation, on page: PDFPage, restoring prior: PDFAnnotation) {
        guard let manager = window?.undoManager else { return }
        manager.registerUndo(withTarget: current) { [weak self, page, prior] installed in
            PDFDocumentSaver.setAnnotationOrder(page.annotations.map { $0 === installed ? prior : $0 }, on: page)
            if let self, self.selectedTextAnnotation === installed {
                self.selectedTextAnnotation = prior
                self.pdfView?.onTextAnnotationSelected?(self.recordFor(annotation: prior, on: page))
            }
            self?.registerTextBoxReplacementUndo(prior, on: page, restoring: installed)
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
            self?.pdfView?.forceRedrawAnnotations()
        }
        manager.setActionName("Edit Text Box")
    }

    /// Registers the inverse of changing a text box's contents, and its redo.
    func registerTextBoxContentsUndo(
        _ annotation: PDFAnnotation,
        on page: PDFPage,
        restoring old: String,
        replacing new: String
    ) {
        guard let undoManager = self.window?.undoManager else { return }
        undoManager.registerUndo(withTarget: annotation) { [weak self, annotation, page] _ in
            annotation.contents = old
            page.removeAnnotation(annotation)
            page.addAnnotation(annotation)
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
            self?.registerTextBoxContentsUndo(annotation, on: page, restoring: new, replacing: old)
            self?.pdfView?.forceRedrawAnnotations()
        }
        undoManager.setActionName("Edit Text Box")
    }

    // MARK: - One ⌘Z across typing and the document

    /// Whether the document's own stack has a step for ⌘Z to reach once typing is exhausted.
    func canUndoPastInlineSession() -> Bool {
        self.window?.undoManager?.canUndo ?? false
    }

    func canRedoPastInlineSession() -> Bool {
        self.window?.undoManager?.canRedo ?? false
    }

    /// ⌘Z with nothing left to undo in the open editor: close the editor and undo the document.
    ///
    /// In Edit Mode an editor is open nearly all the time — clicking the next paragraph commits the
    /// last one and opens a new editor straight away — so refusing the document's stack while one
    /// is open left the edit just made unreachable. The editor is closed without writing anything
    /// it did not change, then the previous step is undone, exactly as one would expect from a
    /// word processor.
    @discardableResult
    func undoPastInlineSession() -> Bool {
        guard inlineTextView != nil else { return false }
        endInlineEditing(commit: didModifyTextDuringSession)
        guard let undoManager = self.window?.undoManager, undoManager.canUndo else { return false }
        undoManager.undo()
        repaintWithHotspots()
        return true
    }

    @discardableResult
    func redoPastInlineSession() -> Bool {
        guard inlineTextView != nil else { return false }
        endInlineEditing(commit: didModifyTextDuringSession)
        guard let undoManager = self.window?.undoManager, undoManager.canRedo else { return false }
        undoManager.redo()
        repaintWithHotspots()
        return true
    }

    public func repositionInlineTextView() {
        guard let tv = inlineTextView,
              let page = inlineEditingPage,
              let pdfView = pdfView else { return }

        if inlineEditingTextLayerID != nil {
            let newScale = max(0.05, pdfView.scaleFactor)
            let prevScale = max(0.05, inlineEditingTextLayerAppliedScale)
            if abs(newScale - prevScale) > 0.005, let storage = tv.textStorage {
                let sel = tv.selectedRange()
                let rescaled = scaledAttributedString(storage, scale: newScale / prevScale)
                storage.setAttributedString(rescaled)
                tv.setSelectedRange(sel)
                inlineEditingTextLayerAppliedScale = newScale
            }
            tv.applyZoomScale(newScale)
            resizeTextLayerInlineEditorFrame(tv, on: page)
            return
        }

        guard let ann = inlineEditingAnnotation else { return }
        let viewRect = pdfView.convert(ann.bounds, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView)
        tv.frame = overlayRect
        
        let scale = pdfView.scaleFactor
        let zoomRatio = scale / max(0.0001, tv.appliedZoomScale)
        tv.applyZoomScale(scale)
        tv.rescaleRunFonts(by: zoomRatio)
    }
    
    public func selectTextAnnotation(matching id: String, onPage pageIndex: Int? = nil) {
        guard let doc = pdfView?.document else { return }
        func trySelect(on page: PDFPage) -> Bool {
            for ann in page.annotations where ann.type == "FreeText" {
                let rec = recordFor(annotation: ann, on: page)
                if rec.id == id {
                    selectedTextAnnotation = ann
                    selectedTextAnnotationPage = page
                    pdfView?.go(to: page)
                    pdfView?.onTextAnnotationSelected?(rec)
                    self.repaintWithHotspots()
                    return true
                }
            }
            return false
        }
        if let pageIndex, pageIndex >= 0, pageIndex < doc.pageCount, let page = doc.page(at: pageIndex) {
            if trySelect(on: page) { return }
        }
        for pageIdx in 0..<doc.pageCount {
            guard let page = doc.page(at: pageIdx) else { continue }
            if trySelect(on: page) { return }
        }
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
        // Support live formatting bar while editing a real PDF content-stream TextLayerItem
        if inlineEditingTextLayerID != nil, let tv = inlineTextView, let storage = tv.textStorage {
            let scale = max(0.05, inlineEditingTextLayerAppliedScale)
            let didChangeFont = (fontSize != nil || isBold != nil || isItalic != nil)
            let didChangeColor = (textColor != nil)
            let sel = tv.selectedRange()
            let targetRange = (sel.length > 0) ? sel : NSRange(location: 0, length: storage.length)
            if targetRange.length > 0 {
                storage.beginEditing()
                storage.enumerateAttributes(in: targetRange, options: []) { attrs, range, _ in
                    if didChangeFont {
                        let f = (attrs[.font] as? NSFont) ?? PDFAnnotationEngine.makeFont(baseFont: nil, size: 14 * scale, isBold: false, isItalic: false)
                        let t = NSFontManager.shared.traits(of: f)
                        let nextSize = (fontSize ?? (f.pointSize / scale)) * scale
                        let nextBold = isBold ?? t.contains(.boldFontMask)
                        let nextItalic = isItalic ?? t.contains(.italicFontMask)
                        let updatedFont = PDFAnnotationEngine.makeFont(baseFont: f, size: max(4.0, nextSize), isBold: nextBold, isItalic: nextItalic)
                        storage.addAttribute(.font, value: updatedFont, range: range)
                        storage.clearPDFFontIdentity(in: range)
                        storage.removeAttribute(.kern, range: range)
                    }
                    if let tc = textColor {
                        storage.addAttribute(.foregroundColor, value: tc, range: range)
                        storage.clearPDFColorSpec(in: range)
                    }
                }
                storage.endEditing()
            }
            if didChangeFont || didChangeColor {
                var nextTyping = tv.typingAttributes
                if didChangeFont {
                    let f = (nextTyping[.font] as? NSFont) ?? PDFAnnotationEngine.makeFont(baseFont: nil, size: 14 * scale, isBold: false, isItalic: false)
                    let t = NSFontManager.shared.traits(of: f)
                    let nextSize = (fontSize ?? (f.pointSize / scale)) * scale
                    let nextBold = isBold ?? t.contains(.boldFontMask)
                    let nextItalic = isItalic ?? t.contains(.italicFontMask)
                    nextTyping[.font] = PDFAnnotationEngine.makeFont(baseFont: f, size: max(4.0, nextSize), isBold: nextBold, isItalic: nextItalic)
                    nextTyping.removeValue(forKey: .kern)
                    nextTyping.removeValue(forKey: .pdfFontIdentity)
                }
                if let tc = textColor {
                    // Update typingAttributes + caret color WITHOUT calling `tv.textColor = tc`,
                    // which in AppKit overwrites `.foregroundColor` across the entire rich textStorage!
                    nextTyping[.foregroundColor] = tc
                    nextTyping.removeValue(forKey: .pdfColorSpec)
                    tv.insertionPointColor = tc
                }
                tv.typingAttributes = nextTyping
                didModifyTextDuringSession = true
            }
            if let page = inlineEditingPage {
                resizeTextLayerInlineEditorFrame(tv, on: page)
            }
            self.repaintWithHotspots()
            return true
        }

        let targetAnn = inlineEditingAnnotation ?? selectedTextAnnotation
        guard let ann = targetAnn else { return false }
        
        PDFAnnotationEngine.shared.updateFreeTextFormatting(
            ann,
            textColor: textColor,
            fontSize: fontSize,
            isBold: isBold,
            isItalic: isItalic,
            alignment: alignment,
            hasBackground: hasBackground,
            backgroundColor: backgroundColor
        )
        
        if let tv = inlineTextView {
            let baseFont = ann.font ?? NSFont.systemFont(ofSize: 14)
            let scale = pdfView?.scaleFactor ?? 1.0
            let resolved = PDFAnnotationEngine.makeFont(
                baseFont: nil,
                size: baseFont.pointSize * scale,
                isBold: baseFont.fontDescriptor.symbolicTraits.contains(.bold),
                isItalic: baseFont.fontDescriptor.symbolicTraits.contains(.italic)
            )
            // Go through typing attributes and the storage rather than `tv.font` and
            // `tv.textColor`, both of which replace the attribute across the entire storage and
            // would wipe mixed per-run styling.
            var typing = tv.typingAttributes
            typing[.font] = resolved
            if let c = ann.fontColor { typing[.foregroundColor] = c }
            tv.typingAttributes = typing
            if let storage = tv.textStorage, storage.length == 0 {
                tv.font = resolved
                if let c = ann.fontColor { tv.textColor = c }
            }
            if let c = ann.fontColor { tv.insertionPointColor = c }
            tv.alignment = ann.alignment
            textDidChange(Notification(name: NSText.didChangeNotification, object: tv))
        }
        
        pdfView?.forceRedrawAnnotations()
        self.repaintWithHotspots()
        return true
    }
    
    public func deleteSelectedAnnotation() {
        if let ann = selectedTextAnnotation, let page = selectedTextAnnotationPage {
            PDFAnnotationEngine.shared.removeAnnotation(ann, from: page, undoManager: self.window?.undoManager)
            selectedTextAnnotation = nil
            selectedTextAnnotationPage = nil
            invalidateLoupeCache()
            pdfView?.onTextAnnotationDeselected?()
            pdfView?.forceRedrawAnnotations()
            self.repaintWithHotspots()
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        } else if let selectedText = activeSelectedTextLayerDisplay(),
                  let doc = pdfView?.document {
            PDFImageLayerStore.configureDocument(doc).deleteTextItem(
                id: selectedText.item.id,
                onPage: selectedText.pageIndex,
                undoManager: self.window?.undoManager
            )
            clearTextLayerSelection()
            pdfView?.invalidateRenderedPage(at: selectedText.pageIndex)
            invalidateLoupeCache()
            self.repaintWithHotspots()
        } else if let selected = activeSelectedImageDisplay(),
                  let doc = pdfView?.document {
            if pendingCommitSprite?.itemID == selected.item.id {
                pendingCommitSprite = nil
                liveImageDragRect = nil
                liveImagePreviewItem = nil
                syncHardwareDragLayers()
            }
            PDFImageLayerStore.configureDocument(doc).deleteItemOrHotspot(
                itemID: selected.item.id,
                on: selected.page,
                undoManager: self.window?.undoManager
            )
            clearImageSelection()
            pdfView?.invalidateRenderedPage(at: selected.pageIndex)
            self.repaintWithHotspots()
        }
    }

    func handleCenters(for frameRect: NSRect) -> [(handle: ResizeHandle, point: CGPoint)] {
        [
            (.bottomLeft, CGPoint(x: frameRect.minX, y: frameRect.minY)),
            (.bottomCenter, CGPoint(x: frameRect.midX, y: frameRect.minY)),
            (.bottomRight, CGPoint(x: frameRect.maxX, y: frameRect.minY)),
            (.middleLeft, CGPoint(x: frameRect.minX, y: frameRect.midY)),
            (.middleRight, CGPoint(x: frameRect.maxX, y: frameRect.midY)),
            (.topLeft, CGPoint(x: frameRect.minX, y: frameRect.maxY)),
            (.topCenter, CGPoint(x: frameRect.midX, y: frameRect.maxY)),
            (.topRight, CGPoint(x: frameRect.maxX, y: frameRect.maxY))
        ]
    }

    internal func clampedHandleCenters(for frameRect: NSRect, within boundsRect: NSRect) -> [(handle: ResizeHandle, point: CGPoint)] {
        let raw = handleCenters(for: frameRect)
        guard !boundsRect.isEmpty, boundsRect.width > 20, boundsRect.height > 20,
              frameRect.intersects(boundsRect) else {
            return raw
        }
        let safe = boundsRect.insetBy(dx: 8.0, dy: 8.0)
        return raw.map { entry in
            let x = min(max(entry.point.x, safe.minX), safe.maxX)
            let y = min(max(entry.point.y, safe.minY), safe.maxY)
            return (entry.handle, CGPoint(x: x, y: y))
        }
    }

    func textWidthHandleCenters(for frameRect: NSRect) -> [(handle: ResizeHandle, point: CGPoint)] {
        [
            (.middleLeft, CGPoint(x: frameRect.minX, y: frameRect.midY)),
            (.middleRight, CGPoint(x: frameRect.maxX, y: frameRect.midY))
        ]
    }

    internal enum SelectionBarAction {
        case copy, duplicate, transparentBg, sendBackward, bringForward, delete
    }

    internal struct SelectionBarButton {
        let action: SelectionBarAction
        let title: String
        let rect: CGRect
        let isDestructive: Bool
    }

    /// Floating selection pill (`Copy | Duplicate | Transparent Bg | Back | Front | Delete`) is shown
    /// ONLY for selected figures/images, NEVER over text boxes or edited slide text.
    internal func selectionActionBarButtons() -> [SelectionBarButton] {
        guard inlineTextView == nil,
              !isDraggingImageItem,
              !isDraggingAnnotation,
              !isDraggingTextLayerItem,
              activeResizeHandle == nil,
              pendingCommitSprite == nil,
              let pdfView = pdfView,
              let selImg = activeSelectedImageDisplay() else { return [] }

        let targetRect = selImg.rect
        let targetPage = selImg.page
        let specs: [(SelectionBarAction, String, Bool)] = [
            (.copy, "Copy", false),
            (.duplicate, "Duplicate", false),
            (.transparentBg, "Transparent Bg", false),
            (.sendBackward, "Back", false),
            (.bringForward, "Front", false),
            (.delete, "Delete", true)
        ]

        let viewport = visibleDocumentViewport()
        let viewRect = pdfView.convert(targetRect, from: targetPage)
        let overlayRect = self.convert(viewRect, from: pdfView).insetBy(dx: -1.5, dy: -1.5)
        guard overlayRect.intersects(viewport) else { return [] }

        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let padX: CGFloat = 7.0
        let barHeight: CGFloat = 24.0
        let gap: CGFloat = 3.0
        let widths = specs.map { ceil(($0.1 as NSString).size(withAttributes: [.font: font]).width) + padX * 2 }
        let totalW = widths.reduce(0, +) + CGFloat(max(0, specs.count - 1)) * gap + 8.0

        let barX = max(viewport.minX + 8, min(overlayRect.midX - totalW * 0.5, viewport.maxX - totalW - 8))
        let preferredTopY = overlayRect.maxY + 8.0
        let barY: CGFloat
        if preferredTopY + barHeight <= viewport.maxY - 46.0 {
            barY = preferredTopY
        } else if overlayRect.minY - barHeight - 8.0 >= viewport.minY + 8.0 {
            barY = overlayRect.minY - barHeight - 8.0
        } else {
            barY = max(viewport.minY + 8.0, min(preferredTopY, viewport.maxY - barHeight - 8.0))
        }

        var cursorX = barX + 4.0
        var buttons: [SelectionBarButton] = []
        for (idx, spec) in specs.enumerated() {
            let w = widths[idx]
            let r = CGRect(x: cursorX, y: barY + 2.0, width: w, height: barHeight - 4.0)
            buttons.append(SelectionBarButton(action: spec.0, title: spec.1, rect: r, isDestructive: spec.2))
            cursorX += w + gap
        }
        return buttons
    }

    internal func hitTestSelectionActionBar(at point: NSPoint) -> SelectionBarAction? {
        for btn in selectionActionBarButtons() {
            if btn.rect.insetBy(dx: -2, dy: -2).contains(point) {
                return btn.action
            }
        }
        return nil
    }

    func performSelectionBarAction(_ action: SelectionBarAction) {
        switch action {
        case .copy:
            _ = copyCurrentSelectionOrFigures()
        case .duplicate:
            _ = duplicateCurrentSelection()
        case .transparentBg:
            _ = makeSelectedFigureBackgroundTransparent()
        case .sendBackward:
            _ = sendSelectedFigureBackward()
        case .bringForward:
            _ = bringSelectedFigureForward()
        case .delete:
            deleteSelectedAnnotation()
        }
    }

    func resolveSelectedFigureContext() -> (store: PDFImageLayerStore, itemID: UUID, page: PDFPage, pageIndex: Int)? {
        guard let pdfView, let doc = pdfView.document else { return nil }
        let store = PDFImageLayerStore.configureDocument(doc)
        if let itemID = selectedImageItemID,
           let page = selectedImagePage {
            let pIdx = doc.index(for: page)
            if pIdx != NSNotFound {
                return (store, itemID, page, pIdx)
            }
        }
        if let sel = store.selectedItem() {
            selectedImageItemID = sel.item.id
            selectedImagePage = sel.page
            return (store, sel.item.id, sel.page, sel.pageIndex)
        }
        return nil
    }

    @discardableResult
    internal func makeSelectedFigureBackgroundTransparent() -> Bool {
        guard let ctx = resolveSelectedFigureContext() else { return false }
        let undo = pdfView?.undoManager ?? self.undoManager
        guard ctx.store.makeBackgroundTransparent(itemID: ctx.itemID, onPage: ctx.pageIndex, page: ctx.page, undoManager: undo) else {
            return false
        }
        invalidateLoupeCache()
        syncHardwareDragLayers()
        pdfView?.invalidateHotspotOverlays()
        self.needsDisplay = true
        pdfView?.onCustomToast?("✓ Removed outer figure background")
        return true
    }

    @discardableResult
    internal func bringSelectedFigureForward() -> Bool {
        adjustSelectedFigureLayer(.bringForward, toast: "✓ Brought figure forward")
    }

    @discardableResult
    internal func sendSelectedFigureBackward() -> Bool {
        adjustSelectedFigureLayer(.sendBackward, toast: "✓ Sent figure backward")
    }

    @discardableResult
    internal func bringSelectedFigureToFront() -> Bool {
        adjustSelectedFigureLayer(.bringToFront, toast: "✓ Brought figure to front")
    }

    @discardableResult
    internal func sendSelectedFigureToBack() -> Bool {
        adjustSelectedFigureLayer(.sendToBack, toast: "✓ Sent figure behind content")
    }

    func adjustSelectedFigureLayer(_ direction: PDFImageLayerStore.LayerAdjustDirection, toast: String) -> Bool {
        guard let ctx = resolveSelectedFigureContext() else { return false }
        let undo = pdfView?.undoManager ?? self.undoManager
        guard ctx.store.adjustLayerOrder(direction, itemID: ctx.itemID, onPage: ctx.pageIndex, undoManager: undo) else {
            return false
        }
        invalidateLoupeCache()
        syncHardwareDragLayers()
        pdfView?.invalidateHotspotOverlays()
        self.needsDisplay = true
        pdfView?.onCustomToast?(toast)
        return true
    }

    func drawSelectionActionBarIfNeeded() {
        let buttons = selectionActionBarButtons()
        guard let first = buttons.first, let last = buttons.last else { return }
        let barRect = CGRect(
            x: first.rect.minX - 4.0,
            y: first.rect.minY - 2.0,
            width: (last.rect.maxX - first.rect.minX) + 8.0,
            height: first.rect.height + 4.0
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 6
        shadow.set()

        NSColor(white: 0.14, alpha: 0.92).setFill()
        let pill = NSBezierPath(roundedRect: barRect, xRadius: barRect.height * 0.5, yRadius: barRect.height * 0.5)
        pill.fill()
        NSShadow().set()

        NSColor.white.withAlphaComponent(0.18).setStroke()
        pill.lineWidth = 0.8
        pill.stroke()

        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        for btn in buttons {
            let isHovered = currentMousePoint.map { btn.rect.contains($0) } ?? false
            if isHovered {
                let hoverColor = btn.isDestructive
                    ? NSColor.systemRed.withAlphaComponent(0.85)
                    : NSColor.white.withAlphaComponent(0.18)
                hoverColor.setFill()
                NSBezierPath(roundedRect: btn.rect, xRadius: btn.rect.height * 0.5, yRadius: btn.rect.height * 0.5).fill()
            }
            let textColor: NSColor = btn.isDestructive
                ? (isHovered ? .white : NSColor(red: 1.0, green: 0.45, blue: 0.45, alpha: 1.0))
                : .white
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            let textSize = (btn.title as NSString).size(withAttributes: attrs)
            let tx = btn.rect.midX - textSize.width * 0.5
            let ty = btn.rect.midY - textSize.height * 0.5
            (btn.title as NSString).draw(at: NSPoint(x: tx, y: ty), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    internal func resizeHandleHitTest(at overlayPoint: NSPoint, forPdfRect pdfRect: CGRect, on page: PDFPage, isTextBox: Bool = false) -> ResizeHandle? {
        guard let pdfView = pdfView else { return nil }
        let viewRect = pdfView.convert(pdfRect, from: page)
        let frameRect = self.convert(viewRect, from: pdfView).insetBy(dx: -1.5, dy: -1.5)
        let hitRadius: CGFloat = isTextBox ? 6.5 : 8.0
        let centers = isTextBox ? textWidthHandleCenters(for: frameRect) : clampedHandleCenters(for: frameRect, within: visibleDocumentViewport())
        for item in centers {
            if abs(overlayPoint.x - item.point.x) <= hitRadius && abs(overlayPoint.y - item.point.y) <= hitRadius {
                return item.handle
            }
        }
        return nil
    }

    func drawSelectionFrame(
        forPdfRect pdfRect: CGRect,
        on page: PDFPage,
        includeHandles: Bool,
        isTextStyle: Bool = false,
        strokeColor: NSColor = NSColor.systemBlue.withAlphaComponent(0.9)
    ) {
        guard let pdfView = pdfView else { return }
        let viewRect = pdfView.convert(pdfRect, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView)
        drawSelectionFrame(forOverlayRect: overlayRect, includeHandles: includeHandles, isTextStyle: isTextStyle, strokeColor: strokeColor)
    }

    func drawSelectionFrame(
        forOverlayRect overlayRect: NSRect,
        includeHandles: Bool,
        isTextStyle: Bool = false,
        strokeColor: NSColor = NSColor.systemBlue.withAlphaComponent(0.9)
    ) {
        let frameRect = overlayRect.insetBy(dx: isTextStyle ? -1.0 : -1.5, dy: isTextStyle ? -1.0 : -1.5)
        let effectiveStroke = isTextStyle ? NSColor.systemBlue.withAlphaComponent(0.55) : strokeColor
        effectiveStroke.setStroke()
        let path = NSBezierPath(roundedRect: frameRect, xRadius: isTextStyle ? 2.0 : 0.0, yRadius: isTextStyle ? 2.0 : 0.0)
        path.lineWidth = isTextStyle ? 1.0 : 1.6
        path.stroke()

        if includeHandles {
            let handleRadius: CGFloat = isTextStyle ? 3.0 : 4.5
            let handleDiameter: CGFloat = handleRadius * 2.0
            let centers = isTextStyle ? textWidthHandleCenters(for: frameRect) : clampedHandleCenters(for: frameRect, within: visibleDocumentViewport())
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isTextStyle ? 0.16 : 0.28)
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowBlurRadius = isTextStyle ? 1.5 : 2.5
            for item in centers {
                let handleRect = CGRect(x: item.point.x - handleRadius, y: item.point.y - handleRadius, width: handleDiameter, height: handleDiameter)
                shadow.set()
                NSColor.white.setFill()
                let circle = NSBezierPath(ovalIn: handleRect)
                circle.fill()
                NSShadow().set()
                effectiveStroke.setStroke()
                circle.lineWidth = isTextStyle ? 1.1 : 1.5
                circle.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let options: NSTrackingArea.Options = [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        self.trackingArea = area
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    public override var acceptsFirstResponder: Bool {
        return true
    }

    // MARK: - Hotspot Hit Testing (Across all visible pages)
    /// Finds the paragraph a click lands in, for editing it as one piece.
    ///
    /// PDFKit segments the page into visual lines well, so it supplies the lines; the content
    /// stream supplies what grouping actually needs — which font drew each line, at what size, and
    /// whether it paints ink at all. Only lines near the click are inspected, because a paragraph
    /// cannot reach further than that and inspecting a whole dense page on every click would be
    /// wasted work.
    func textBlock(at pagePoint: CGPoint, on page: PDFPage) -> PDFTextBlockModel.Block? {
        // A paragraph will not reach further than this band, so nothing else is inspected: a
        // dense page would otherwise be read in full on every click.
        let blocks = textBlocks(on: page, near: pagePoint, window: 160)
        return PDFTextBlockModel.block(at: pagePoint, in: blocks)
    }

    /// Every paragraph on the page, in reading order.
    ///
    /// Cross-block navigation and page-level select-all both need the whole page rather than the
    /// band around a click, and both need the blocks ordered as a reader would meet them. Cached
    /// for the duration of an editing session, because arrowing from block to block would
    /// otherwise re-read the page on every hop.
    func pageTextBlocks(on page: PDFPage) -> [PDFTextBlockModel.Block] {
        if let cached = cachedPageBlocks, cached.pageRef === page { return cached.blocks }
        let ordered = PDFTextBlockModel.readingOrder(of: textBlocks(on: page, near: nil, window: 0))
        cachedPageBlocks = (pageRef: page, blocks: ordered)
        return ordered
    }

    /// Builds the block model from the page's visual lines, optionally limited to a band.
    ///
    /// PDFKit segments the page into visual lines well, so it supplies the lines; the content
    /// stream supplies what grouping actually needs — which font drew each line, at what size,
    /// and whether it paints ink at all.
    func textBlocks(
        on page: PDFPage,
        near pagePoint: CGPoint?,
        window: CGFloat
    ) -> [PDFTextBlockModel.Block] {
        guard let pdfView = pdfView, let document = pdfView.document else { return [] }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return [] }
        guard let baseData = PDFImageLayerStore.configureDocument(document).ensureBaseData() else {
            return []
        }
        let cache = PDFContentStreamEditor.documentCache(for: document)

        guard let pageSelection = page.selection(for: page.bounds(for: .mediaBox)) else { return [] }
        let visualLines = pageSelection.selectionsByLine()
        guard !visualLines.isEmpty else { return [] }

        var modelLines: [PDFTextBlockModel.Line] = []
        for lineSelection in visualLines {
            let bounds = lineSelection.bounds(for: page)
            guard !bounds.isNull, bounds.width > 0.5, bounds.height > 0.5 else { continue }
            // Distance to the line's rect, not to its middle row: on a rotated page a line is a
            // tall strip, and its middle can be far from a click that lands squarely on it.
            if let pagePoint, bounds.insetBy(dx: -window, dy: -window).contains(pagePoint) == false { continue }
            let text = (lineSelection.string ?? "").trimmingCharacters(in: .newlines)
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            guard let inspected = PDFContentStreamEditor.inspectTextLineRuns(
                onPage: pageIndex,
                intersectingRect: bounds,
                inBaseData: baseData,
                cacheHandle: cache
            ), let firstRun = inspected.runs.first else {
                continue
            }
            let paintsInk = inspected.runs.contains { $0.renderingMode != 3 && $0.renderingMode != 7 }
            modelLines.append(PDFTextBlockModel.Line(
                text: text,
                rect: bounds,
                baseline: inspected.anchorBaseline,
                fontSize: firstRun.fontSize,
                resourceName: firstRun.resourceName,
                angleRadians: inspected.angleRadians,
                isDecodable: inspected.decodedTextReliable,
                paintsInk: paintsInk
            ))
        }
        guard !modelLines.isEmpty else { return [] }

        // Figures and vector art separate paragraphs, however well the metrics agree.
        var obstacles: [CGRect] = []
        if let ink = NativePDFExtractor.shared.scanPageInk(on: page) {
            obstacles = ink.images.map(\.rect) + ink.vectorPrimitives.map(\.rect)
        }

        return PDFTextBlockModel.blocks(from: modelLines, obstacles: obstacles)
    }

    // MARK: - Walking the caret between paragraphs

    /// Moves the caret out of the paragraph being edited and into the next one in reading order.
    ///
    /// Returns true when another paragraph took the caret. The one being left is closed first,
    /// and when it was never typed into it is closed with **no commit and no undo entry at all**:
    /// walking a caret across a page must not rewrite a byte of it or leave anything behind on
    /// the undo stack. Only a paragraph that was actually modified is committed.
    @discardableResult
    func navigateOutOfActiveBlock(
        _ exit: InlinePDFTextView.EdgeExit,
        columnOffset: CGFloat
    ) -> Bool {
        guard let tv = inlineTextView,
              let page = inlineEditingPage,
              let pdfView = pdfView,
              let doc = pdfView.document,
              let itemID = inlineEditingTextLayerID else { return false }

        let blocks = pageTextBlocks(on: page)
        guard blocks.count > 1 else { return false }

        let currentIndex: Int? = {
            if let current = activeTextBlock, let firstLine = current.lines.first {
                let anchor = CGPoint(x: firstLine.rect.midX, y: firstLine.rect.midY)
                if let idx = blocks.firstIndex(where: { $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(anchor) }) {
                    return idx
                }
            }
            let pageIndex = doc.index(for: page)
            if pageIndex != NSNotFound,
               let store = PDFImageLayerStore.store(for: doc),
               let tItem = store.textItem(id: itemID, onPage: pageIndex) {
                let targetRect = tItem.baselineRect.width > 0.5 ? tItem.baselineRect : tItem.rect
                let anchor = CGPoint(x: targetRect.midX, y: targetRect.midY)
                return blocks.firstIndex(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(anchor) })
            }
            return nil
        }()
        guard let currentIndex else { return false }

        let desiredOverlayX = tv.frame.minX + columnOffset
        let overlayPt = NSPoint(x: desiredOverlayX, y: tv.frame.midY)
        let column = pdfView.convert(self.convert(overlayPt, to: pdfView), to: page).x

        let direction: PDFTextBlockModel.CaretExit
        switch exit {
        case .up: direction = .up
        case .down: direction = .down
        case .pageStart: direction = .pageStart
        case .pageEnd: direction = .pageEnd
        }
        guard let landed = PDFTextBlockModel.landing(
            in: blocks, from: currentIndex, going: direction, column: column
        ), landed.blockIndex != currentIndex else { return false }

        let landing = landed.line
        // Project target line into visual overlay coordinates so rotated (/Rotate 90/180/270) pages
        // preserve horizontal visual caret X accurately.
        let targetOverlayRect = self.convert(pdfView.convert(landing.rect, from: page), from: pdfView).standardized
        let clampedOverlayX: CGFloat
        switch direction {
        case .pageStart:
            clampedOverlayX = targetOverlayRect.minX + 0.5
        case .pageEnd:
            clampedOverlayX = max(targetOverlayRect.minX + 0.5, targetOverlayRect.maxX - 0.5)
        case .up, .down:
            clampedOverlayX = min(
                max(desiredOverlayX, targetOverlayRect.minX + 0.5),
                max(targetOverlayRect.minX + 0.5, targetOverlayRect.maxX - 0.5)
            )
        }
        let landingOverlayPt = NSPoint(x: clampedOverlayX, y: targetOverlayRect.midY)

        isNavigatingBetweenBlocks = true
        endInlineEditing(commit: didModifyTextDuringSession)
        isNavigatingBetweenBlocks = false

        beginInPlaceEditingOfPDFText(
            rect: landing.rect,
            text: landing.text,
            on: page,
            clickPointInOverlay: landingOverlayPt
        )
        return inlineTextView != nil
    }

    // MARK: - Page-level select-all

    /// The page's editable text as one selection.
    ///
    /// Built from the block model, which is what makes the exclusions right: an invisible `3 Tr`
    /// or `7 Tr` OCR layer and any run the engine cannot read back are already filtered out of
    /// it. Selecting text the app cannot faithfully edit or copy would misrepresent what it can
    /// do with the page.
    func editableTextSelection(on page: PDFPage) -> PDFSelection? {
        let blocks = pageTextBlocks(on: page)
        guard !blocks.isEmpty else { return nil }

        var pieces: [PDFSelection] = []
        for block in blocks {
            for line in block.lines {
                if let piece = page.selection(for: line.rect) { pieces.append(piece) }
            }
        }
        guard let combined = pieces.first else { return nil }
        for piece in pieces.dropFirst() { combined.add(piece) }
        return combined
    }

    /// Page-level `⌘A`. While a paragraph is open for editing this is never reached: the keystroke
    /// belongs to the `NSTextView`, which selects that paragraph, exactly as it should.
    @discardableResult
    func selectAllEditableTextOnCurrentPage() -> Bool {
        guard let pdfView = pdfView, let page = pdfView.currentPage,
              let selection = editableTextSelection(on: page),
              !(selection.string ?? "").isEmpty else { return false }
        pdfView.setCurrentSelection(selection, animate: false)
        self.repaintWithHotspots()
        return true
    }

    // MARK: - Overflow hint

    /// Where the paragraph being edited has grown into the one below it, if it has.
    ///
    /// A PDF page cannot reflow onto the next page, so a paragraph that outgrows its space has
    /// nowhere to put the extra lines and will simply overlap its neighbour. That is worth
    /// showing — quietly. This returns the overlapping band in overlay coordinates so `draw` can
    /// mark it, and `nil` whenever there is nothing to say.
    func activeBlockOverflowBand() -> NSRect? {
        guard let tv = inlineTextView,
              inlineEditingTextLayerID != nil,
              let page = inlineEditingPage,
              let pdfView = pdfView,
              let current = activeTextBlock,
              let currentFirstLine = current.lines.first else { return nil }

        let blocks = pageTextBlocks(on: page)
        let anchor = CGPoint(x: currentFirstLine.rect.midX, y: currentFirstLine.rect.midY)
        guard let index = blocks.firstIndex(where: {
            $0.rect.insetBy(dx: -1, dy: -1).contains(anchor)
        }), blocks.indices.contains(index + 1) else { return nil }

        let next = blocks[index + 1]
        // Only a paragraph genuinely below this one can be grown into; the next block in reading
        // order may be the top of the next column.
        guard next.rect.maxY < current.rect.maxY else { return nil }

        let nextTopView = pdfView.convert(CGPoint(x: next.rect.minX, y: next.rect.maxY), from: page)
        let nextTopOverlay = self.convert(nextTopView, from: pdfView)
        let editorBottom = tv.frame.minY
        guard editorBottom < nextTopOverlay.y - 0.5 else { return nil }

        let nextRightView = pdfView.convert(CGPoint(x: next.rect.maxX, y: next.rect.maxY), from: page)
        let nextRightOverlay = self.convert(nextRightView, from: pdfView)
        let width = max(tv.frame.width, nextRightOverlay.x - nextTopOverlay.x)
        return NSRect(
            x: min(tv.frame.minX, nextTopOverlay.x),
            y: editorBottom,
            width: max(8, width),
            height: nextTopOverlay.y - editorBottom
        )
    }

    /// Hands the text system the session's private undo manager.
    ///
    /// `NSTextView` asks its delegate for an undo manager before falling back to the responder
    /// chain, and the responder chain ends at the window's — the document's. Answering here keeps
    /// typing undo where it belongs: with the view doing the typing.
    public func undoManager(for view: NSTextView) -> UndoManager? {
        (view as? InlinePDFTextView)?.typingUndoManager ?? view.undoManager
    }

    /// Opens the undo group for an editing session, on the first keystroke rather than on opening
    /// the editor, so merely clicking into text and clicking away leaves the undo stack alone.
    func openTextEditingUndoGroupIfNeeded() {
        guard !hasOpenTextEditingUndoGroup, let undoManager = self.window?.undoManager else { return }
        undoManager.beginUndoGrouping()
        undoManager.setActionName("Edit Text")
        hasOpenTextEditingUndoGroup = true
    }

    /// Closes the session's undo group, making the whole session one `⌘Z`.
    func closeTextEditingUndoGroup() {
        guard hasOpenTextEditingUndoGroup, let undoManager = self.window?.undoManager else {
            hasOpenTextEditingUndoGroup = false
            return
        }
        undoManager.endUndoGrouping()
        hasOpenTextEditingUndoGroup = false
    }

    /// Whether a page point sits on text this app will actually let you edit.
    ///
    /// A figure, or empty space, is not editable text. Neither is text the engine cannot read: an
    /// unmapped subset, a symbol font, or a Type 3 glyph with no procedure. Offering a caret there
    /// would invite an edit that the write-back must then refuse, so the pointer stays an arrow.
    func isEditableTextPoint(_ pagePoint: CGPoint, on page: PDFPage) -> Bool {
        if let document = pdfView?.document {
            let pageIndex = document.index(for: page)
            if pageIndex != NSNotFound,
               let baseData = PDFImageLayerStore.configureDocument(document).ensureBaseData(),
               let cachedLines = PDFContentStreamEditor.cachedEditableLines(
                   onPage: pageIndex,
                   inBaseData: baseData,
                   cacheHandle: PDFContentStreamEditor.documentCache(for: document)
               ) {
                let hitsCachedEditableLine = cachedLines.contains {
                    $0.paintsInk && $0.isDecodable && $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(pagePoint)
                }
                guard hitsCachedEditableLine else { return false }
                guard let selection = page.selectionForWord(at: pagePoint),
                      let text = selection.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
                let bounds = selection.bounds(for: page)
                return !bounds.isNull && bounds.contains(pagePoint)
            }
        }

        // Fallback when baseData or content stream parsing is unavailable (e.g., encrypted PDF):
        guard let selection = page.selectionForWord(at: pagePoint),
              let text = selection.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let bounds = selection.bounds(for: page)
        return !bounds.isNull && bounds.contains(pagePoint)
    }

    internal func hotspot(at overlayPoint: NSPoint) -> (hotspot: Hotspot, page: PDFPage)? {
        guard let pdfView = pdfView, let doc = pdfView.document else { return nil }
        let viewport = visibleDocumentViewport()
        guard viewport.contains(overlayPoint) else { return nil }

        let mouseLocInPdfView = self.convert(overlayPoint, to: pdfView)
        // Find which page is specifically under this point
        guard let page = pdfView.page(for: mouseLocInPdfView, nearest: false) else { return nil }
        let pagePoint = pdfView.convert(mouseLocInPdfView, to: page)
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let pageIndex = doc.index(for: page)
        guard pageIndex != NSNotFound else { return nil }

        let prepared = pdfView.preparedHotspots(forPage: pageIndex)

        // Smallest element takes precedence (e.g. text label inside a figure); text wins a tie, as before.
        var best: Hotspot? = nil
        var bestArea = CGFloat.greatestFiniteMagnitude
        func consider(_ spots: [Hotspot]) {
            for h in spots {
                // An invisible OCR box paints nothing, so there is nothing there to click. Left in
                // the running it would win on area over the figure it sits on — which on a scanned
                // page is the only thing worth clicking.
                guard !h.isInvisibleOCR else { continue }
                let area = h.width * h.height
                let tied = abs(area - bestArea) < 1e-9
                let paintedLater = h.kind == .image && best?.kind == .image
                    && (h.drawIndex ?? -1) > (best?.drawIndex ?? -1)
                guard tied ? paintedLater : area < bestArea else { continue }
                if h.contains(pagePoint, inFrame: h.pdfRect(in: pageBounds, rotation: page.rotation)) {
                    best = h
                    bestArea = area
                }
            }
        }
        if pdfView.isTextHotspotsVisible && !pdfView.isSnipModeActive { consider(prepared.texts) }
        if pdfView.isImageHotspotsVisible || pdfView.isSnipModeActive { consider(pdfView.activeImageHotspots(on: page, pageIndex: pageIndex)) }

        return best.map { ($0, page) }
    }

    /// Whether clicking this annotation does something in the viewer (opens a note, selects a text box).
    /// Used on every mouse move, so it reads page text only for the rare markup that carries a note.
    func isHiddenFigureMask(_ ann: PDFAnnotation) -> Bool {
        ann.contents == "__extractinteract_mask__" || ann.userName == "ExtractInteract_FigureMask" || ann.userName == "ExtractInteract_EditableImage"
    }

    internal func isInteractive(_ ann: PDFAnnotation, on page: PDFPage) -> Bool {
        if isHiddenFigureMask(ann) { return false }
        switch ann.type ?? "" {
        case "Highlight", "Underline", "StrikeOut":
            let contents = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !contents.isEmpty else { return false }
            let quote = page.selection(for: ann.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            return contents != (quote ?? contents)
        default:
            return true
        }
    }

}
