//
//  PDFAnnotationEngine.swift
//  ExtractInteract
//
//  Engine managing native PDFKit annotations, highlights, pop-out sticky notes,
//  undo/redo registration, and student Markdown study guide export.
//

import Foundation
import AppKit
import CoreText
import PDFKit
import os

extension Notification.Name {
    public static let PDFAnnotationsDidChange = Notification.Name("ExtractInteract_PDFAnnotationsDidChange")
}

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFAnnotationEngine")

// MARK: - Native Preview-Grade Vector FreeText Annotation
// Like PDFAnnotation, each instance belongs to its document. The UI owns live
// instances. A save worker creates fresh instances from value snapshots for its
// private PDFDocument. No instance is sent across isolation domains.
nonisolated public final class NativeFreeTextAnnotation: PDFAnnotation {
    // A FreeText annotation with no /C has no painted background. PDFKit
    // can supply the default note color when asked for .color after reopen.
    static func backgroundFill(of annotation: PDFAnnotation) -> NSColor {
        if let native = annotation as? NativeFreeTextAnnotation {
            return native.hasBackgroundFill ? native.customBackgroundColor : .clear
        }
        guard annotation.value(forAnnotationKey: .color) != nil else { return .clear }
        return annotation.color
    }

    public var hasBackgroundFill: Bool = false
    public var customBackgroundColor: NSColor = .clear
    /// When set by interactive 8-handle resizing, typing/formatting wraps within this fixed width instead of expanding horizontally across the slide.
    public var explicitWidth: CGFloat? = nil

    private nonisolated static let offscreenThreadKey = "ExtractInteract_OffscreenRenderDepth"

    public nonisolated static var isOffscreenRenderingOnCurrentThread: Bool {
        (Thread.current.threadDictionary[offscreenThreadKey] as? Int ?? 0) > 0
    }

    /// Runs `body` with on-screen annotation suppression disabled on the current thread
    /// so save, print, thumbnail, Retina crop, vector PDF export, and loupe capture draw full vector content.
    public nonisolated static func withOffscreenRendering<T>(_ body: () throws -> T) rethrows -> T {
        let dict = Thread.current.threadDictionary
        let prev = dict[offscreenThreadKey] as? Int ?? 0
        dict[offscreenThreadKey] = prev + 1
        defer {
            if prev == 0 {
                dict.removeObject(forKey: offscreenThreadKey)
            } else {
                dict[offscreenThreadKey] = prev
            }
        }
        return try body()
    }

    /// Suppresses PDFKit's 72-DPI `PDFPageLayerAnnotationEffect` tile rendering on screen so
    /// `PDFOverlayView` renders vector-crisp Retina content directly while preserving full-quality offscreen rendering.
    public nonisolated static func shouldSuppressOnScreenLayer(in context: CGContext, bounds: CGRect) -> Bool {
        guard !isOffscreenRenderingOnCurrentThread else { return false }
        // CALayer backing stores and Quartz PDF streams are not bitmap contexts.
        // Query only geometry common to every CGContext. A full page at (0, 0)
        // must still draw an annotation at its origin.
        let clip = context.boundingBoxOfClipPath
        guard !clip.isEmpty, !clip.isInfinite,
              abs(clip.width - bounds.width) < 0.5,
              abs(clip.height - bounds.height) < 0.5 else { return false }
        let mappedOrigin = bounds.origin.applying(context.ctm)
        return hypot(mappedOrigin.x, mappedOrigin.y) < 0.5
    }

    public override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let text = contents, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        
        // Suppress on-screen 72-DPI blurry bitmap/tile rendering in PDFPageLayerAnnotationEffect at any zoom factor;
        // PDFOverlayView renders 100% vector-crisp Retina typography directly on screen.
        // Full vector drawing is preserved for offscreen export, saving, printing, thumbnails, and Loupe.
        if page is NativePDFPage, Self.shouldSuppressOnScreenLayer(in: context, bounds: self.bounds) {
            return
        }
        
        context.saveGState()
        // The PDF appearance stream is clipped to its annotation rectangle.
        // Apply that same edge to live drawings, including the outside half of a stroke.
        context.clip(to: bounds)

        // 1. Background fill ONLY if explicitly enabled by user (default is NO background)
        if hasBackgroundFill && customBackgroundColor != NSColor.clear && customBackgroundColor.alphaComponent > 0.05 {
            context.setFillColor(customBackgroundColor.cgColor)
            if self.userName == "ExtractInteract_InPlaceTextEdit" {
                context.fill(self.bounds)
            } else {
                let path = CGPath(roundedRect: self.bounds, cornerWidth: 3, cornerHeight: 3, transform: nil)
                context.addPath(path)
                context.fillPath()
            }
        }
        
        // 2. Border stroke ONLY if explicitly enabled with lineWidth > 0.1
        if let border = self.border, border.lineWidth > 0.1 {
            context.setStrokeColor((self.fontColor ?? .black).cgColor)
            context.setLineWidth(border.lineWidth)
            context.stroke(self.bounds)
        }
        
        // 3. Render pure crisp Quartz vector typography (Retina & ProMotion native)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)
        context.interpolationQuality = .high
        
        let font = self.font ?? NSFont(name: "Helvetica", size: 14) ?? NSFont.systemFont(ofSize: 14)
        let textColor = self.fontColor ?? NSColor.black
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = self.alignment
        paragraphStyle.lineBreakMode = .byWordWrapping
        
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ]
        
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let lines = text.components(separatedBy: "\n")
        let useFramesetter = lines.count > 1 || (explicitWidth ?? 0) > 0
        
        if !useFramesetter {
            let ctLine = CTLineCreateWithAttributedString(attrStr as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
            
            var startX = self.bounds.minX + 2.0
            if self.alignment == .center {
                startX = self.bounds.minX + max(0, (self.bounds.width - lineWidth) / 2.0)
            } else if self.alignment == .right {
                startX = self.bounds.maxX - lineWidth - 2.0
            }
            
            let baselineY = self.bounds.minY + descent + 1.0
            context.textPosition = CGPoint(x: startX, y: baselineY)
            CTLineDraw(ctLine, context)
        } else {
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
            let path = CGMutablePath()
            path.addRect(self.bounds.insetBy(dx: 2.0, dy: 1.0))
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attrStr.length), path, nil)
            CTFrameDraw(frame, context)
        }
        
        context.restoreGState()
    }
}

@MainActor
public final class PDFAnnotationEngine {
    public static let shared = PDFAnnotationEngine()
    
    private init() {}
    
    // PDFKit fills in the local account name by default. Clear it on creation.
    // Keep any existing author on imported annotations when editing them.

    // MARK: - Highlight & Text Markup Creation
    
    /// Creates a native PDFKit highlight/underline/strikethrough annotation for a given selection.
    /// Accurately computes tight quad points per text line matching Apple Preview.app.
    @discardableResult
    public func addHighlight(
        to page: PDFPage,
        pageIndex: Int,
        selection: PDFSelection,
        color: StudentHighlightColor = .yellow,
        style: StudentMarkupStyle = .highlight,
        customNote: String? = nil,
        undoManager: UndoManager? = nil
    ) -> PDFAnnotation? {
        let overallBounds = selection.bounds(for: page)
        guard overallBounds.width > 0 && overallBounds.height > 0 else { return nil }
        
        // Map style to PDFAnnotationSubtype
        let subtype: PDFAnnotationSubtype
        switch style {
        case .highlight: subtype = .highlight
        case .underline: subtype = .underline
        case .strikeOut: subtype = .strikeOut
        case .note: subtype = .highlight
        case .freeText: subtype = .freeText
        case .ink: subtype = .ink
        case .shape: subtype = .square
        case .image: subtype = .stamp
        }
        
        let annotation = PDFAnnotation(bounds: overallBounds, forType: subtype, withProperties: nil)
        annotation.userName = ""
        annotation.color = color.solidNSColor
        annotation.modificationDate = Date()
        
        // Line-by-line tight quadrilateral points conforming to ISO 32000 PDF standard
        let lineSelections = selection.selectionsByLine()
        var quadPoints: [NSValue] = []
        for lineSel in lineSelections {
            let b = lineSel.bounds(for: page)
            guard b.width > 0 && b.height > 0 else { continue }
            // In PDFKit, quadrilateralPoints are in points relative to annotation.bounds origin
            let p1 = NSPoint(x: b.minX - overallBounds.minX, y: b.maxY - overallBounds.minY)
            let p2 = NSPoint(x: b.maxX - overallBounds.minX, y: b.maxY - overallBounds.minY)
            let p3 = NSPoint(x: b.minX - overallBounds.minX, y: b.minY - overallBounds.minY)
            let p4 = NSPoint(x: b.maxX - overallBounds.minX, y: b.minY - overallBounds.minY)
            quadPoints.append(contentsOf: [
                NSValue(point: p1),
                NSValue(point: p2),
                NSValue(point: p3),
                NSValue(point: p4)
            ])
        }
        if !quadPoints.isEmpty {
            annotation.quadrilateralPoints = quadPoints
        }
        
        // In Preview.app, a highlight does NOT have contents unless the user explicitly added a note!
        // DO NOT set selected text snippet as contents, otherwise PDFKit treats every highlight as having a note
        // and displays the ugly default yellow annotation bubble!
        if let note = customNote, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            annotation.contents = note
        } else {
            annotation.contents = nil
        }
        
        page.addAnnotation(annotation)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        
        registerUndoForAddition(annotation, on: page, undoManager: undoManager)
        
        return annotation
    }
    
    // MARK: - Sticky Note Creation
    
    /// Places a native sticky note icon on the page with pop-out text contents.
    @discardableResult
    public func addStickyNote(
        to page: PDFPage,
        pageIndex: Int,
        at point: CGPoint,
        color: StudentHighlightColor = .yellow,
        text: String = "",
        undoManager: UndoManager? = nil
    ) -> PDFAnnotation {
        let size: CGFloat = 24.0
        let noteBounds = CGRect(x: point.x - size / 2.0, y: point.y - size / 2.0, width: size, height: size)
        
        let annotation = PDFAnnotation(bounds: noteBounds, forType: .text, withProperties: nil)
        annotation.userName = ""
        annotation.color = color.solidNSColor
        annotation.contents = text
        annotation.modificationDate = Date()
        
        page.addAnnotation(annotation)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        
        registerUndoForAddition(annotation, on: page, undoManager: undoManager)
        
        return annotation
    }

    // MARK: - Native FreeText Box Creation (Preview.app Compatible)
    
    /// Computes the optimal bounds size for a FreeText box given its text content, font, and optional fixed wrap width.
    public static func calculateFreeTextSize(
        for text: String,
        font: NSFont,
        minWidth: CGFloat = 16.0,
        maxWidth: CGFloat = 600.0,
        fixedWidth: CGFloat? = nil
    ) -> CGSize {
        var displayText = text.isEmpty ? " " : text
        if displayText.hasSuffix("\n") {
            displayText += " "
        }
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        let attr: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle
        ]
        let attrStr = NSAttributedString(string: displayText, attributes: attr)
        let lines = displayText.components(separatedBy: "\n")

        if let fixedW = fixedWidth, fixedW > 0 {
            let clampedW = max(minWidth, min(maxWidth, fixedW))
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRangeMake(0, attrStr.length),
                nil,
                CGSize(width: max(8.0, clampedW - 6.0), height: CGFloat.greatestFiniteMagnitude),
                nil
            )
            let minSingleLineH = ceil(font.ascender - font.descender + font.leading) + 4.0
            let height = max(minSingleLineH, ceil(suggested.height) + 4.0)
            return CGSize(width: clampedW, height: height)
        }
        
        if lines.count <= 1 {
            let ctLine = CTLineCreateWithAttributedString(attrStr as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
            // Generous 10pt horizontal margin prevents AppKit NSTextView from prematurely wrapping the last character
            let width = max(minWidth, min(maxWidth, ceil(lineWidth) + 10.0))
            let height = ceil(ascent + descent + leading) + 4.0
            return CGSize(width: width, height: height)
        } else {
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRangeMake(0, attrStr.length),
                nil,
                CGSize(width: max(8.0, maxWidth - 10.0), height: CGFloat.greatestFiniteMagnitude),
                nil
            )
            let width = max(minWidth, min(maxWidth, ceil(suggested.width) + 10.0))
            let height = ceil(suggested.height) + 4.0
            return CGSize(width: width, height: height)
        }
    }
    
    /// Constructs an NSFont with specified point size, bold, and italic traits while preserving `baseFont`'s family when compatible.
    public static func makeFont(baseFont: NSFont?, size: CGFloat, isBold: Bool, isItalic: Bool) -> NSFont {
        if let base = baseFont,
           let family = base.familyName,
           !family.isEmpty,
           !family.hasPrefix(".") {
            var traits: NSFontTraitMask = []
            if isBold { traits.insert(.boldFontMask) }
            if isItalic { traits.insert(.italicFontMask) }
            let weight = isBold ? 9 : 5
            if let matched = NSFontManager.shared.font(withFamily: family, traits: traits, weight: weight, size: size) {
                let gotTraits = NSFontManager.shared.traits(of: matched)
                let boldOK = !isBold || gotTraits.contains(.boldFontMask)
                let italicOK = !isItalic || gotTraits.contains(.italicFontMask)
                if boldOK && italicOK {
                    return matched
                }
                var symTraits: NSFontDescriptor.SymbolicTraits = []
                if isBold { symTraits.insert(.bold) }
                if isItalic { symTraits.insert(.italic) }
                let desc = NSFontDescriptor(fontAttributes: [.family: family]).withSymbolicTraits(symTraits)
                if let descFont = NSFont(descriptor: desc, size: size) {
                    return descFont
                }
                if !isBold && !isItalic {
                    return matched
                }
            }
        }
        let fontName: String
        if isBold && isItalic {
            fontName = "Helvetica-BoldOblique"
        } else if isBold {
            fontName = "Helvetica-Bold"
        } else if isItalic {
            fontName = "Helvetica-Oblique"
        } else {
            fontName = "Helvetica"
        }
        if let f = NSFont(name: fontName, size: size) {
            return f
        }
        if isBold && isItalic {
            let boldFont = NSFont.boldSystemFont(ofSize: size)
            return NSFontManager.shared.convert(boldFont, toHaveTrait: .italicFontMask)
        } else if isBold {
            return NSFont.boldSystemFont(ofSize: size)
        } else if isItalic {
            return NSFontManager.shared.convert(NSFont.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
        } else {
            return NSFont.systemFont(ofSize: size)
        }
    }

    /// Places a native PDFKit FreeText annotation (Text Box) directly on the slide, clamped within page bounds.
    @discardableResult
    public func addFreeTextBox(
        to page: PDFPage,
        pageIndex: Int,
        at point: CGPoint,
        color: StudentHighlightColor = .yellow,
        text: String = "",
        allowEmpty: Bool = false,
        fontSize: CGFloat = 14.0,
        fontColor: NSColor = .black,
        isBold: Bool = false,
        isItalic: Bool = false,
        alignment: NSTextAlignment = .left,
        undoManager: UndoManager? = nil
    ) -> PDFAnnotation {
        let pageBounds = page.bounds(for: .mediaBox)
        let initialText = (text.isEmpty && !allowEmpty) ? "Text" : text
        let font = Self.makeFont(baseFont: nil, size: fontSize, isBold: isBold, isItalic: isItalic)
        let measureSample = initialText.isEmpty ? "Type text…" : initialText
        let size = Self.calculateFreeTextSize(for: measureSample, font: font, minWidth: initialText.isEmpty ? 96.0 : 64.0)
        
        // Center the box horizontally and vertically on the target point
        var originX = point.x - (size.width / 2.0)
        if originX + size.width > pageBounds.maxX - 10 {
            originX = max(pageBounds.minX + 10, pageBounds.maxX - size.width - 10)
        }
        if originX < pageBounds.minX + 10 {
            originX = pageBounds.minX + 10
        }
        
        var originY = point.y - (size.height / 2.0)
        if originY < pageBounds.minY + 10 {
            originY = pageBounds.minY + 10
        }
        if originY + size.height > pageBounds.maxY - 10 {
            originY = max(pageBounds.minY + 10, pageBounds.maxY - size.height - 10)
        }
        
        let boxBounds = CGRect(x: originX, y: originY, width: size.width, height: size.height)
        
        let annotation = NativeFreeTextAnnotation(bounds: boxBounds, forType: .freeText, withProperties: nil)
        annotation.userName = ""
        annotation.contents = initialText
        annotation.font = font
        annotation.fontColor = fontColor
        annotation.hasBackgroundFill = false
        annotation.customBackgroundColor = .clear
        annotation.color = NSColor.clear
        annotation.alignment = alignment
        
        // Ensure no black box border is stroked around the text (matches Apple Preview pure text)
        annotation.border = nil
        let zeroBorder = PDFBorder()
        zeroBorder.lineWidth = 0.0
        annotation.border = zeroBorder
        
        annotation.modificationDate = Date()
        
        page.addAnnotation(annotation)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        
        registerUndoForAddition(annotation, on: page, undoManager: undoManager)
        
        return annotation
    }
    
    // MARK: - Undo & Redo Registration
    
    private func registerUndoForAddition(
        _ annotation: PDFAnnotation,
        on page: PDFPage,
        undoManager: UndoManager?
    ) {
        guard let undoManager = undoManager else { return }
        // Registered against the annotation itself, not the shared engine, so the step can be
        // dropped on its own when the box is discarded empty. The closures hold the annotation,
        // so the target can never be freed while its step is still on the stack.
        undoManager.registerUndo(withTarget: annotation) { [weak self, annotation] _ in
            page.removeAnnotation(annotation)
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)

            // Register REDO
            undoManager.registerUndo(withTarget: annotation) { [weak self, annotation] _ in
                page.addAnnotation(annotation)
                NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
                self?.registerUndoForAddition(annotation, on: page, undoManager: undoManager)
            }
        }
    }
    
    // MARK: - Annotation Management
    
    /// Removes an annotation and registers an undo step to restore it.
    public func removeAnnotation(
        _ annotation: PDFAnnotation,
        from page: PDFPage,
        undoManager: UndoManager? = nil
    ) {
        _ = PDFDocumentSaver.AnnotationOrder.of(page)
        let current = page.annotations
        guard current.contains(where: { $0 === annotation }) else { return }
        let popup = annotation.popup
        let removed = current.enumerated().filter { _, item in
            item === annotation || item === popup || (item.type == "Popup" &&
                (item.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/Parent")) as? PDFAnnotation) === annotation)
        }
        // Some PDFKit hosts detach the child automatically when the parent
        // disappears. Remove the child first so file-only documents agree.
        for (_, item) in removed where item !== annotation { page.removeAnnotation(item) }
        if page.annotations.contains(where: { $0 === annotation }) { page.removeAnnotation(annotation) }
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        
        guard let undoManager = undoManager else { return }
        undoManager.registerUndo(withTarget: self) { engine in
            var wanted = page.annotations
            for (index, item) in removed { wanted.insert(item, at: min(index, wanted.count)) }
            if let popup, annotation.popup !== popup { annotation.popup = popup }
            PDFDocumentSaver.setAnnotationOrder(wanted, on: page)
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
            
            // Register REDO
            undoManager.registerUndo(withTarget: engine) { engine in
                engine.removeAnnotation(annotation, from: page, undoManager: undoManager)
            }
        }
    }
    
    /// Updates note contents, modification date, and automatically resizes FreeText annotations to fit multi-line text.
    public func updateAnnotationContents(
        _ annotation: PDFAnnotation,
        text: String,
        autoResize: Bool = true,
        notify: Bool = true
    ) {
        annotation.contents = text
        annotation.modificationDate = Date()
        
        if autoResize && annotation.type == "FreeText", let page = annotation.page {
            let font = annotation.font ?? NSFont.systemFont(ofSize: 14.0)
            let currentBounds = annotation.bounds
            let pageBounds = page.bounds(for: .mediaBox)
            let minW: CGFloat = 16.0
            let fixedW = (annotation as? NativeFreeTextAnnotation)?.explicitWidth
            let newSize = Self.calculateFreeTextSize(for: text, font: font, minWidth: minW, maxWidth: pageBounds.width - 20, fixedWidth: fixedW)
            
            let topY = currentBounds.maxY
            var newOriginY = topY - newSize.height
            if newOriginY < pageBounds.minY + 5 {
                newOriginY = pageBounds.minY + 5
            }
            var newOriginX = currentBounds.origin.x
            if newOriginX + newSize.width > pageBounds.maxX - 5 {
                newOriginX = max(pageBounds.minX + 5, pageBounds.maxX - newSize.width - 5)
            }
            annotation.bounds = CGRect(x: newOriginX, y: newOriginY, width: newSize.width, height: newSize.height)
        }
        
        if notify {
            NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: annotation.page)
        }
    }
    
    /// Updates full text formatting options (Font, Size, Bold, Italic, Alignment, Color, Background) for a FreeText annotation.
    public func updateFreeTextFormatting(
        _ annotation: PDFAnnotation,
        textColor: NSColor? = nil,
        fontSize: CGFloat? = nil,
        isBold: Bool? = nil,
        isItalic: Bool? = nil,
        alignment: NSTextAlignment? = nil,
        hasBackground: Bool? = nil,
        backgroundColor: NSColor? = nil,
        undoManager: UndoManager? = nil
    ) {
        guard annotation.type == "FreeText" else { return }
        
        if let tc = textColor {
            annotation.fontColor = tc
        }
        
        let currentFont = annotation.font ?? NSFont.systemFont(ofSize: 14.0)
        let traits = NSFontManager.shared.traits(of: currentFont)
        let curSize = currentFont.pointSize
        let curBold = traits.contains(.boldFontMask)
        let curItalic = traits.contains(.italicFontMask)
        
        let newSize = fontSize ?? curSize
        let newBold = isBold ?? curBold
        let newItalic = isItalic ?? curItalic
        
        if fontSize != nil || isBold != nil || isItalic != nil {
            let updatedFont = Self.makeFont(baseFont: currentFont, size: newSize, isBold: newBold, isItalic: newItalic)
            annotation.font = updatedFont
        }
        
        if let align = alignment {
            annotation.alignment = align
        }
        
        if let hasBg = hasBackground {
            let isInPlace = (annotation.userName == "ExtractInteract_InPlaceTextEdit")
            if isInPlace && hasBg,
               let native = annotation as? NativeFreeTextAnnotation,
               native.hasBackgroundFill {
                // Preserve seamless sampled slide background color & zero border on in-place PDF text edits
            } else {
                if let native = annotation as? NativeFreeTextAnnotation {
                    native.hasBackgroundFill = hasBg
                    native.customBackgroundColor = hasBg ? (backgroundColor ?? NSColor.systemYellow.withAlphaComponent(0.25)) : .clear
                }
                if hasBg {
                    annotation.color = backgroundColor ?? NSColor.systemYellow.withAlphaComponent(0.25)
                    let border = PDFBorder()
                    border.lineWidth = isInPlace ? 0.0 : 1.0
                    annotation.border = border
                } else {
                    annotation.color = NSColor.clear
                    annotation.border = nil
                    let zeroBorder = PDFBorder()
                    zeroBorder.lineWidth = 0.0
                    annotation.border = zeroBorder
                }
            }
        } else if annotation.color == NSColor.clear {
            if let native = annotation as? NativeFreeTextAnnotation {
                native.hasBackgroundFill = false
                native.customBackgroundColor = .clear
            }
            annotation.color = NSColor.clear
            annotation.border = nil
            let zeroBorder = PDFBorder()
            zeroBorder.lineWidth = 0.0
            annotation.border = zeroBorder
        }
        
        // Auto-resize bounds if font changed
        if let page = annotation.page {
            let font = annotation.font ?? NSFont.systemFont(ofSize: 14.0)
            let currentBounds = annotation.bounds
            let minW: CGFloat = 16.0
            let pageBounds = page.bounds(for: .mediaBox)
            let fixedW = (annotation as? NativeFreeTextAnnotation)?.explicitWidth
            let newSize = Self.calculateFreeTextSize(for: annotation.contents ?? "", font: font, minWidth: minW, maxWidth: pageBounds.width - 20, fixedWidth: fixedW)
            let topY = currentBounds.maxY
            var newOriginY = topY - newSize.height
            if newOriginY < pageBounds.minY + 5 {
                newOriginY = pageBounds.minY + 5
            }
            annotation.bounds = CGRect(x: currentBounds.origin.x, y: newOriginY, width: newSize.width, height: newSize.height)
        }
        
        annotation.modificationDate = Date()
    }
    
    /// Updates annotation color.
    public func updateAnnotationColor(
        _ annotation: PDFAnnotation,
        color: StudentHighlightColor,
        undoManager: UndoManager? = nil
    ) {
        let oldColor = StudentHighlightColor.closest(to: (annotation.type == "FreeText") ? (annotation.fontColor ?? annotation.color) : annotation.color)
        if annotation.type == "FreeText" {
            annotation.fontColor = color.solidNSColor
        } else {
            annotation.color = color.solidNSColor
        }
        annotation.modificationDate = Date()
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: annotation.page)
        
        guard let undoManager = undoManager else { return }
        undoManager.registerUndo(withTarget: self) { engine in
            engine.updateAnnotationColor(annotation, color: oldColor, undoManager: undoManager)
        }
    }
    
    // MARK: - Native In-Page Figure Editing (Move, Resize, Delete, Insert — 100% Quartz/PDFKit)

    /// Extracts the highest-resolution `CGImage` backing from an `NSImage` (preserving 3x Retina crops and stitched containers).
    static func fullResolutionCGImage(from image: NSImage) -> CGImage? {
        if let bestRep = image.representations
            .compactMap({ $0 as? NSBitmapImageRep })
            .max(by: { ($0.pixelsWide * $0.pixelsHigh) < ($1.pixelsWide * $1.pixelsHigh) }),
           let cg = bestRep.cgImage {
            return cg
        }
        var proposed = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
            ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Samples the dominant slide background color strictly from a 2–12 pt exterior ring outside `pdfRect`
    /// so deleting or detaching an embedded figure never samples interior pixels of dark photos.
    public nonisolated static func sampleBackgroundColor(on page: PDFPage, around pdfRect: CGRect) -> NSColor {
        let pageBounds = page.bounds(for: .mediaBox)
        let pad: CGFloat = 12.0
        let sampleBox = pdfRect.insetBy(dx: -pad, dy: -pad).intersection(pageBounds)
        guard sampleBox.width > 4 && sampleBox.height > 4 else { return .white }

        let targetW = 120
        let targetH = 120
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: targetW * targetH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .white }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let transform = page.transform(for: .mediaBox)
        let visualSample = sampleBox.applying(transform).standardized
        guard visualSample.width > 0 && visualSample.height > 0 else { return .white }
        let sx = CGFloat(targetW) / visualSample.width
        let sy = CGFloat(targetH) / visualSample.height
        ctx.saveGState()
        ctx.scaleBy(x: sx, y: sy)
        ctx.translateBy(x: -visualSample.origin.x, y: -visualSample.origin.y)
        ctx.clip(to: visualSample)
        NativeFreeTextAnnotation.withOffscreenRendering {
            page.draw(with: .mediaBox, to: ctx)
        }
        // Explicitly clear the figure interior + 2pt safety margin to alpha=0 so ONLY exterior margin pixels remain opaque.
        let visualExcluded = pdfRect.insetBy(dx: -2.0, dy: -2.0).applying(transform).standardized
        ctx.clear(visualExcluded)
        ctx.restoreGState()

        var histogram: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
        for y in 0..<targetH {
            for x in 0..<targetW {
                let idx = (y * targetW + x) * 4
                let alpha = pixels[idx + 3]
                guard alpha >= 250 else { continue }
                let r = Int(pixels[idx])
                let g = Int(pixels[idx + 1])
                let b = Int(pixels[idx + 2])
                let bucket = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                var entry = histogram[bucket] ?? (0, 0, 0, 0)
                entry.count += 1
                entry.r += r
                entry.g += g
                entry.b += b
                histogram[bucket] = entry
            }
        }
        guard let best = histogram.values.max(by: { $0.count < $1.count }), best.count > 0 else {
            return .white
        }
        return NSColor(
            srgbRed: CGFloat(best.r) / (CGFloat(best.count) * 255.0),
            green: CGFloat(best.g) / (CGFloat(best.count) * 255.0),
            blue: CGFloat(best.b) / (CGFloat(best.count) * 255.0),
            alpha: 1.0
        )
    }

    /// Commits a geometry change (and optional FreeText wrap width / font change) with full Undo/Redo support.
    public func moveOrResizeAnnotation(
        _ annotation: PDFAnnotation,
        from oldBounds: CGRect,
        to newBounds: CGRect,
        oldExplicitWidth: CGFloat? = nil,
        newExplicitWidth: CGFloat? = nil,
        oldFont: NSFont? = nil,
        newFont: NSFont? = nil,
        on page: PDFPage,
        undoManager: UndoManager? = nil
    ) {
        annotation.bounds = newBounds
        if let native = annotation as? NativeFreeTextAnnotation {
            native.explicitWidth = newExplicitWidth
        }
        if let nf = newFont {
            annotation.font = nf
        }
        annotation.modificationDate = Date()
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)

        guard let undoManager = undoManager else { return }
        undoManager.registerUndo(withTarget: self) { engine in
            engine.moveOrResizeAnnotation(
                annotation,
                from: newBounds,
                to: oldBounds,
                oldExplicitWidth: newExplicitWidth,
                newExplicitWidth: oldExplicitWidth,
                oldFont: newFont,
                newFont: oldFont,
                on: page,
                undoManager: undoManager
            )
        }
    }

    // MARK: - Extraction & Study Guide Export
    
    /// Explicit bulk conversion for callers that own the annotations. It can
    /// discard custom appearances and prune abandoned empty boxes. Never use
    /// this operation when opening a file or refreshing the Notes list.
    public func normalizeTextBoxes(in document: PDFDocument) {
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            normalizeTextBoxes(on: page)
        }
    }

    /// Infers font size, bold/italic traits, foreground ink color, and surrounding slide background color
    /// for an existing PDF text region so in-place edits blend naturally with the slide.
    public static func estimateTextStyle(
        on page: PDFPage,
        in pdfRect: CGRect,
        text: String
    ) -> (fontSize: CGFloat, textColor: NSColor, backgroundColor: NSColor, isBold: Bool, isItalic: Bool) {
        let bgColor = sampleBackgroundColor(on: page, around: pdfRect)
        let bgSRGB = bgColor.usingColorSpace(.sRGB) ?? bgColor
        let bgLum = 0.299 * bgSRGB.redComponent + 0.587 * bgSRGB.greenComponent + 0.114 * bgSRGB.blueComponent

        var detectedSize: CGFloat? = nil
        var detectedBold = false
        var detectedItalic = false
        var detectedColor: NSColor? = nil

        if let sel = page.selection(for: pdfRect),
           let attr = sel.attributedString,
           attr.length > 0 {
            var fontSizes: [CGFloat] = []
            var boldChars = 0
            var italicChars = 0
            var totalChars = 0
            attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length), options: []) { attrs, range, _ in
                let len = range.length
                totalChars += len
                if let f = attrs[.font] as? NSFont {
                    fontSizes.append(f.pointSize)
                    let traits = NSFontManager.shared.traits(of: f)
                    if traits.contains(.boldFontMask) { boldChars += len }
                    if traits.contains(.italicFontMask) { italicChars += len }
                }
                // Take the colour the document actually reports. A luminance gate used to discard
                // any colour within 0.15 of the background, which silently turned dark red on
                // white into black — exactly the case this needs to preserve.
                if detectedColor == nil, let c = attrs[.foregroundColor] as? NSColor {
                    detectedColor = c
                }
            }
            if !fontSizes.isEmpty {
                let sorted = fontSizes.sorted()
                detectedSize = sorted[sorted.count / 2]
            }
            if totalChars > 0 {
                detectedBold = (boldChars * 2 >= totalChars)
                detectedItalic = (italicChars * 2 >= totalChars)
            }
        }

        let lineCount = max(1, text.components(separatedBy: "\n").count)
        let fallbackSize = max(9.0, min(64.0, (pdfRect.height / CGFloat(lineCount)) * 0.78))
        // A detected size is reported as measured. Rounding it used to turn 15.984 pt into 16, and
        // clamping it moved any genuinely tiny or very large size. Only the guessed fallback, which
        // is derived from the box height rather than from the font, is bounded.
        let finalSize: CGFloat
        if let detectedSize, detectedSize > 0 {
            finalSize = detectedSize
        } else {
            finalSize = fallbackSize
        }
        let finalTextColor = detectedColor ?? (bgLum > 0.45 ? NSColor.black : NSColor.white)
        return (finalSize, finalTextColor, bgColor, detectedBold, detectedItalic)
    }

    /// Creates a seamless background-matched `NativeFreeTextAnnotation` directly over an existing PDF text block
    /// so the user can edit within or after existing PDF text natively with full Undo (`⌘Z`) and Preview.app compatibility.
    @discardableResult
    public func createInPlaceTextEdit(
        on page: PDFPage,
        pageIndex: Int,
        originalRect: CGRect,
        text: String,
        undoManager: UndoManager? = nil
    ) -> NativeFreeTextAnnotation {
        let pageBounds = page.bounds(for: .mediaBox)
        let style = Self.estimateTextStyle(on: page, in: originalRect, text: text)
        let font = Self.makeFont(baseFont: nil, size: style.fontSize, isBold: style.isBold, isItalic: style.isItalic)

        // Cover original PDF text completely (2pt horizontal / 1.5pt vertical safety margin) and keep column wrap width
        let paddedRect = originalRect.insetBy(dx: -2.0, dy: -1.5).intersection(pageBounds)
        let baseRect = paddedRect.isNull ? originalRect : paddedRect
        let targetWidth = min(max(baseRect.width + 12.0, 48.0), max(48.0, pageBounds.width - 16.0))
        let fitted = Self.calculateFreeTextSize(
            for: text,
            font: font,
            minWidth: 48.0,
            maxWidth: pageBounds.width - 16.0,
            fixedWidth: targetWidth
        )
        let finalW = max(baseRect.width, fitted.width)
        let finalH = max(baseRect.height, fitted.height)
        let originX = min(max(pageBounds.minX + 4.0, baseRect.minX), max(pageBounds.minX + 4.0, pageBounds.maxX - finalW - 4.0))
        let originY = max(pageBounds.minY + 4.0, baseRect.maxY - finalH)
        let finalBounds = CGRect(x: originX, y: originY, width: finalW, height: finalH)

        let annotation = NativeFreeTextAnnotation(bounds: finalBounds, forType: .freeText, withProperties: nil)
        annotation.contents = text
        annotation.font = font
        annotation.fontColor = style.textColor
        annotation.hasBackgroundFill = true
        annotation.customBackgroundColor = style.backgroundColor
        annotation.color = style.backgroundColor
        annotation.alignment = .left
        annotation.explicitWidth = finalW

        let zeroBorder = PDFBorder()
        zeroBorder.lineWidth = 0.0
        annotation.border = zeroBorder
        annotation.modificationDate = Date()
        annotation.userName = "ExtractInteract_InPlaceTextEdit"

        page.addAnnotation(annotation)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        registerUndoForAddition(annotation, on: page, undoManager: undoManager)
        return annotation
    }

    /// The editor draws a draft. Keep the imported object and its original
    /// appearance available until an edit is actually committed.
    func editableTextBox(from ann: PDFAnnotation) -> NativeFreeTextAnnotation {
        let native = NativeFreeTextAnnotation(bounds: ann.bounds, forType: .freeText, withProperties: nil)
        native.contents = ann.contents
        native.userName = ann.userName
        native.shouldDisplay = ann.shouldDisplay
        native.shouldPrint = ann.shouldPrint
        native.font = ann.font ?? Self.makeFont(baseFont: nil, size: 14, isBold: false, isItalic: false)
        native.fontColor = ann.fontColor ?? .black
        let fill = NativeFreeTextAnnotation.backgroundFill(of: ann)
        native.hasBackgroundFill = fill.alphaComponent > 0.05
        native.customBackgroundColor = fill
        native.color = fill
        native.alignment = ann.alignment
        let order = ann.page.map { PDFDocumentSaver.AnnotationOrder.of($0) }
        order?.inherit(ann, by: native)
        if let name = ann.value(forAnnotationKey: .name) as? String {
            native.setValue(name, forAnnotationKey: .name)
        }
        let border = PDFBorder()
        if order?.hasExplicitBorder(ann) != false, let original = ann.border {
            border.lineWidth = original.lineWidth
            border.style = original.style
            border.dashPattern = original.dashPattern
        } else {
            border.lineWidth = 0
        }
        native.border = border
        native.modificationDate = ann.modificationDate
        return native
    }

    /// `normalizeTextBoxes(in:)` for one page.
    public func normalizeTextBoxes(on page: PDFPage, excluding activeAnnotation: PDFAnnotation? = nil) {
        for ann in page.annotations where ann.type == "FreeText" {
            if let active = activeAnnotation, ann === active {
                continue
            }
            let trimmedText = ann.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Only prune stale empty text boxes abandoned by the user (older than 3s), never freshly created active ones!
            if let modDate = ann.modificationDate, Date().timeIntervalSince(modDate) > 3.0, trimmedText.isEmpty {
                page.removeAnnotation(ann)
                continue
            }
            if let native = ann as? NativeFreeTextAnnotation {
                if !native.hasBackgroundFill {
                    native.customBackgroundColor = .clear
                    native.color = NSColor.clear
                    let zeroBorder = PDFBorder()
                    zeroBorder.lineWidth = 0.0
                    native.border = zeroBorder
                }
            } else {
                let native = editableTextBox(from: ann)
                page.removeAnnotation(ann)
                page.addAnnotation(native)
            }
        }
    }

    /// Lists all academic annotations sorted by page and layout position. This only reads the document.
    public func extractAllAnnotations(from document: PDFDocument) -> [StudentAnnotationRecord] {
        var records: [StudentAnnotationRecord] = []
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            records.append(contentsOf: annotationRecords(on: page, pageIndex: pageIndex))
        }
        // Sort chronologically by slide, then from top of page downwards
        return records.sorted {
            if $0.pageIndex != $1.pageIndex {
                return $0.pageIndex < $1.pageIndex
            }
            return $0.rect.maxY > $1.rect.maxY
        }
    }

    /// The academic annotations of one page, from the top of the page downwards. This only reads the page.
    public func annotationRecords(on page: PDFPage, pageIndex: Int) -> [StudentAnnotationRecord] {
        var records: [StudentAnnotationRecord] = []
        for ann in page.annotations {
            guard let typeStr = ann.type else { continue }
            // Ignore PDF document links, navigation targets, popups, widgets, and background figure masks
            if typeStr == "Link" || typeStr == "Popup" || typeStr == "Widget" || ann.destination != nil || ann.url != nil {
                continue
            }
            if ann.contents == "__extractinteract_mask__" || ann.userName == "ExtractInteract_FigureMask" || ann.userName == "ExtractInteract_EditableImage" {
                continue
            }
            let effectiveAnn = ann
            let style: StudentMarkupStyle
            switch typeStr {
            case "Highlight": style = .highlight
            case "Underline": style = .underline
            case "StrikeOut": style = .strikeOut
            case "Text": style = .note
            case "FreeText": style = .freeText
            case "Ink": style = .ink
            case "Stamp": style = .image
            case "Circle", "Square", "Line", "Polygon", "PolyLine": style = .shape
            case "Link", "Widget", "Popup":
                // Exclude structural navigation links and form controls from student study notes
                continue
            default:
                // Preserve and display other markup styles rather than silently dropping them
                style = .shape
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
            
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: effectiveAnn, on: pageIndex),
                pageIndex: pageIndex,
                style: style,
                color: color,
                selectedText: quoteText,
                noteText: noteText,
                date: effectiveAnn.modificationDate ?? Date(),
                rect: effectiveAnn.bounds,
                annotation: effectiveAnn,
                page: page
            )
            records.append(record)
        }
        
        return records.sorted { $0.rect.maxY > $1.rect.maxY }
    }
    
    /// Formats all student annotations into a Markdown study guide organized under the document's
    /// Table of Contents section headings (cross-linked) for Obsidian, Notion, or Apple Notes.
    public func exportStudyGuideMarkdown(from document: PDFDocument, title: String) -> String {
        let records = extractAllAnnotations(from: document)
        guard !records.isEmpty else {
            return "# Study Notes: \(title)\n\n_No highlights or notes recorded in this document._"
        }

        var outlineEntries: [(pageIndex: Int, title: String)] = []
        if let root = document.outlineRoot {
            func walk(_ node: PDFOutline) {
                for i in 0..<node.numberOfChildren {
                    guard let child = node.child(at: i) else { continue }
                    let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let targetPage = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
                    if !label.isEmpty, let pg = targetPage {
                        let idx = document.index(for: pg)
                        if idx >= 0 && idx != NSNotFound {
                            outlineEntries.append((idx, label))
                        }
                    }
                    walk(child)
                }
            }
            walk(root)
        }
        outlineEntries.sort { $0.pageIndex < $1.pageIndex }

        func sectionTitle(for pageIdx: Int) -> String? {
            outlineEntries.last(where: { $0.pageIndex <= pageIdx })?.title
        }
        
        var md = "# Study Notes: \(title)\n"
        md += "_Exported from Extract & Interact • \(Date().formatted(date: .abbreviated, time: .shortened))_\n\n"
        
        let grouped = Dictionary(grouping: records, by: { $0.pageIndex })
        let sortedPages = grouped.keys.sorted()
        var currentSection: String? = nil
        
        for pageIdx in sortedPages {
            if let sec = sectionTitle(for: pageIdx), sec != currentSection {
                currentSection = sec
                md += "## \(sec)\n\n"
            }
            let items = grouped[pageIdx] ?? []
            let pageHeadingPrefix = (currentSection != nil) ? "###" : "##"
            md += "\(pageHeadingPrefix) Slide / Page \(pageIdx + 1)\n\n"
            for item in items {
                let colorEmoji: String
                switch item.color {
                case .yellow: colorEmoji = "🟡"
                case .green: colorEmoji = "🟢"
                case .blue: colorEmoji = "🔵"
                case .pink: colorEmoji = "🔴"
                case .purple: colorEmoji = "🟣"
                }
                
                if item.style == .note {
                    md += "- \(colorEmoji) **Note**: \(item.noteText.isEmpty ? "(Empty note)" : item.noteText)\n\n"
                } else if item.style == .freeText {
                    md += "- ✏️ **Text Box**: \(item.noteText.isEmpty ? "(Empty text)" : item.noteText)\n\n"
                } else if item.style == .image {
                    md += "- 🖼️ **Figure**: \(item.noteText)\n\n"
                } else if item.style == .ink {
                    md += "- 🖋️ **Drawing / Ink**: \(item.noteText)\n\n"
                } else if item.style == .shape {
                    md += "- 📐 **Shape**: \(item.noteText)\n\n"
                } else {
                    if !item.selectedText.isEmpty {
                        md += "> \(colorEmoji) \"\(item.selectedText)\"\n"
                    }
                    if !item.noteText.isEmpty && item.noteText != item.selectedText {
                        md += "\n  - 💭 **Note**: \(item.noteText)\n"
                    }
                    md += "\n"
                }
            }
        }
        return md
    }
}
