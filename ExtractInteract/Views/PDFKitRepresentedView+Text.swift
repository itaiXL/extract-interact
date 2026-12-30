import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Native Preview-Style Inline Text View
public final class InlinePDFTextView: NSTextView {
    public enum FormatShortcut {
        case bold, italic, increaseSize, decreaseSize
    }

    /// Where the caret was trying to go when it was already at the edge of this block.
    public enum EdgeExit {
        case up, down, pageStart, pageEnd
    }

    public var onCommit: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onEscape: (() -> Void)?
    public var onFormatShortcut: ((FormatShortcut) -> Void)?
    /// Asked when the caret tries to leave this block. Returning true means the host moved the
    /// caret into another block, so this view must not also move it — it no longer exists.
    ///
    /// The `CGFloat` is the caret's horizontal offset inside this view, so the block the caret
    /// lands in can put it in the same column rather than at the start of a line.
    public var onExitEdge: ((EdgeExit, CGFloat) -> Bool)?
    public var placeholderText: String = "Type text…"

    /// Width available beside a figure, in unzoomed page points. Resolve the image
    /// placements once on opening an editor, never during typing or scrolling.
    var widthBeforeFigure: CGFloat?

    /// The PDF's embedded subset may advertise a glyph whose outline and advance
    /// were stripped. AppKit then gives several typed letters the same position.
    /// Use the installed writing face only for new typing. The original characters,
    /// PDF resource identity, undo coalescing and attributed paste are left alone.
    var typingFaces: [String: NSFontDescriptor] = [:]

    public override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if insertString is String, !typingFaces.isEmpty,
           let font = typingAttributes[.font] as? NSFont,
           let face = typingFaces[font.fontName],
           let completeFont = NSFont(descriptor: face, size: font.pointSize), font != completeFont {
            var next = typingAttributes
            next[.font] = completeFont
            typingAttributes = next
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }
    
    public override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        configure()
    }
    
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }
    
    private func configure() {
        self.drawsBackground = false
        self.isRichText = false
        self.importsGraphics = false
        self.isFieldEditor = false
        self.allowsUndo = true
        self.focusRingType = .none
        self.isContinuousSpellCheckingEnabled = false
        self.isAutomaticQuoteSubstitutionEnabled = false
        self.isAutomaticDashSubstitutionEnabled = false
        self.isAutomaticTextReplacementEnabled = false
        // Matches NativeFreeTextAnnotation CoreText frame inset (dx: 2.0, dy: 1.0) scaled dynamically per zoom level
        self.textContainerInset = NSSize(width: 0, height: 1)
        self.isHorizontallyResizable = false
        self.isVerticallyResizable = false
        if let tc = self.textContainer {
            tc.widthTracksTextView = true
            tc.lineFragmentPadding = 2.0
        }
    }

    // MARK: - Undo isolation

    /// This editing session's own undo stack, kept strictly apart from the document's.
    ///
    /// `NSTextView` registers its typing undo with *itself* as the target, and `NSUndoManager`
    /// does not retain its targets. Share the document's manager and every keystroke leaves an
    /// action pointing at this view; the view is torn down when the edit finishes, and the next
    /// `⌘Z` sends `_undoRedoTextOperation:` into freed memory. That is a crash, not a glitch.
    ///
    /// Keeping typing undo private means those actions die with the view that owns them, and the
    /// document's stack only ever carries the single action the commit registers — which is also
    /// what makes one `⌘Z` undo a whole editing session rather than one character of it.
    public let typingUndoManager = UndoManager()

    /// Overridden so the text system cannot reach the window's manager through the responder
    /// chain. `NSResponder` documents this as the hook for supplying a custom undo manager.
    public override var undoManager: UndoManager? { typingUndoManager }

    /// Takes this view off any undo stack that could outlive it.
    ///
    /// Belt and braces: isolation above should mean the document's manager never saw this view at
    /// all, but a dangling target is a crash rather than a cosmetic problem, so the view is swept
    /// out of the document's stack explicitly on the way out.
    public func detachFromUndoStacks(documentUndoManager: UndoManager?) {
        documentUndoManager?.removeAllActions(withTarget: self)
        typingUndoManager.removeAllActions()
    }

    // MARK: - One ⌘Z across typing and the document

    /// Ends the session and undoes the document's previous step. Asked only once this session's
    /// own typing has nothing left to undo.
    public var undoPastSession: (() -> Bool)?
    public var redoPastSession: (() -> Bool)?
    /// Whether the document has a step for ⌘Z to reach past this session.
    public var canUndoPastSession: (() -> Bool)?
    public var canRedoPastSession: (() -> Bool)?

    /// ⌘Z undoes this session's typing first; once that is exhausted it reaches the document, so
    /// the edit committed a moment ago in the previous paragraph is never out of reach.
    @objc public func undo(_ sender: Any?) {
        if typingUndoManager.canUndo {
            typingUndoManager.undo()
        } else {
            _ = undoPastSession?()
        }
    }

    @objc public func redo(_ sender: Any?) {
        if typingUndoManager.canRedo {
            typingUndoManager.redo()
        } else {
            _ = redoPastSession?()
        }
    }

    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            return typingUndoManager.canUndo || (canUndoPastSession?() ?? false)
        case #selector(redo(_:)):
            return typingUndoManager.canRedo || (canRedoPastSession?() ?? false)
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    /// The zoom currently baked into this view's font sizes and kerning, so a later zoom can be
    /// applied as a ratio rather than by imposing one font over the whole text storage.
    public private(set) var appliedZoomScale: CGFloat = 1.0

    public func applyZoomScale(_ scale: CGFloat) {
        let clamped = max(0.25, scale)
        self.textContainerInset = NSSize(width: 0, height: 1.0 * clamped)
        self.textContainer?.lineFragmentPadding = 2.0 * clamped
        self.appliedZoomScale = clamped
    }

    /// Rescales every run's **own** face and kerning by `ratio`.
    ///
    /// Assigning `font` replaces the font across the entire text storage, so a box holding mixed
    /// bold or differently sized runs would be flattened to one font by a zoom. Scaling each run
    /// through its own descriptor keeps the mix intact, and `.kern` is a length so it scales too.
    public func rescaleRunFonts(by ratio: CGFloat) {
        guard let storage = textStorage, storage.length > 0,
              ratio > 0, abs(ratio - 1.0) > 1e-6 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)

        // Collect first, then apply. Mutating inside `enumerateAttribute` can make it revisit a
        // range, and `.kern` is multiplicative — a range scaled twice ends up at ratio squared.
        // (A font assignment is idempotent, which is why only kerning exposes this.)
        var fontUpdates: [(NSRange, NSFont)] = []
        var kernUpdates: [(NSRange, CGFloat)] = []

        storage.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let size = max(0.5, font.pointSize * ratio)
            let scaled = NSFont(descriptor: font.fontDescriptor, size: size)
                ?? NSFont(name: font.fontName, size: size)
                ?? font
            fontUpdates.append((range, scaled))
        }
        storage.enumerateAttribute(.kern, in: fullRange, options: []) { value, range, _ in
            guard let kern = value as? CGFloat, kern != 0 else { return }
            kernUpdates.append((range, kern * ratio))
        }

        storage.beginEditing()
        for (range, font) in fontUpdates { storage.addAttribute(.font, value: font, range: range) }
        for (range, kern) in kernUpdates { storage.addAttribute(.kern, value: kern, range: range) }
        storage.endEditing()
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: self.font ?? NSFont.systemFont(ofSize: 14),
                .foregroundColor: (self.textColor ?? NSColor.labelColor).withAlphaComponent(0.38)
            ]
            let padX = (self.textContainer?.lineFragmentPadding ?? 2.0) + self.textContainerOrigin.x
            let padY = self.textContainerOrigin.y
            (placeholderText as NSString).draw(at: NSPoint(x: padX, y: padY), withAttributes: attrs)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), !flags.contains(.control), !flags.contains(.option) {
            // ⌘Return commits inline text editing cleanly (standard macOS multi-line commit)
            if event.keyCode == 36 || event.keyCode == 76 {
                (onCommit ?? onEscape)?()
                return true
            }
            let key = CustomPDFView.canonicalShortcutKey(for: event)
            if !flags.contains(.shift) {
                if key == "b" {
                    onFormatShortcut?(.bold)
                    return true
                }
                if key == "i" {
                    onFormatShortcut?(.italic)
                    return true
                }
            }
            if key == "=" || key == "+" {
                onFormatShortcut?(.increaseSize)
                return true
            }
            if key == "-" || key == "_" {
                onFormatShortcut?(.decreaseSize)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
    
    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            (onCancel ?? onEscape)?()
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Walking out of the block

    /// The caret's horizontal offset from this view's left edge.
    ///
    /// Taken through `firstRect(forCharacterRange:)` because that is the one measurement that is
    /// defined for an insertion point: a zero-length glyph range has no bounding rect of its own.
    public func caretColumnOffset() -> CGFloat {
        guard self.window != nil else { return 0 }
        let caretLoc = selectedRange().location
        let caret = NSRange(location: caretLoc, length: 0)
        let onScreen = firstRect(forCharacterRange: caret, actualRange: nil)
        if onScreen.width.isFinite, onScreen.origin.x.isFinite, onScreen != .zero {
            let inWindow = NSRect(
                origin: self.window?.convertPoint(fromScreen: onScreen.origin) ?? .zero,
                size: onScreen.size
            )
            let localX = self.convert(inWindow.origin, from: nil).x
            if localX.isFinite && localX > 0.5 {
                return localX
            }
        }
        if let layoutManager, let storage = textStorage {
            if caretLoc >= storage.length, storage.string.hasSuffix("\n") {
                return max(0, layoutManager.extraLineFragmentRect.minX)
            }
            if storage.length > 0 {
                let gIdx = layoutManager.glyphIndexForCharacter(at: min(caretLoc, storage.length - 1))
                let pt = layoutManager.location(forGlyphAt: gIdx)
                if pt.x.isFinite {
                    return max(0, pt.x)
                }
            }
        }
        return 0
    }

    /// Whether the caret shares a line fragment with the very start of the text.
    private var caretIsOnFirstLine: Bool {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
            return true
        }
        let rawLoc = selectedRange().location
        if rawLoc >= storage.length && storage.string.hasSuffix("\n") {
            return false
        }
        let location = min(rawLoc, storage.length - 1)
        var firstRange = NSRange(location: 0, length: 0)
        var caretRange = NSRange(location: 0, length: 0)
        _ = layoutManager.lineFragmentRect(
            forGlyphAt: layoutManager.glyphIndexForCharacter(at: 0),
            effectiveRange: &firstRange
        )
        _ = layoutManager.lineFragmentRect(
            forGlyphAt: layoutManager.glyphIndexForCharacter(at: location),
            effectiveRange: &caretRange
        )
        _ = textContainer
        return firstRange.location == caretRange.location
    }

    /// Whether the caret shares a line fragment with the very end of the text.
    private var caretIsOnLastLine: Bool {
        guard let layoutManager, let storage = textStorage, storage.length > 0 else { return true }
        let rawLoc = selectedRange().location
        if rawLoc >= storage.length && storage.string.hasSuffix("\n") {
            return true
        }
        let location = min(rawLoc, storage.length - 1)
        var lastRange = NSRange(location: 0, length: 0)
        var caretRange = NSRange(location: 0, length: 0)
        _ = layoutManager.lineFragmentRect(
            forGlyphAt: layoutManager.glyphIndexForCharacter(at: storage.length - 1),
            effectiveRange: &lastRange
        )
        _ = layoutManager.lineFragmentRect(
            forGlyphAt: layoutManager.glyphIndexForCharacter(at: location),
            effectiveRange: &caretRange
        )
        return lastRange.location == caretRange.location
    }

    public override func moveUp(_ sender: Any?) {
        if caretIsOnFirstLine, onExitEdge?(.up, caretColumnOffset()) == true { return }
        super.moveUp(sender)
    }

    public override func moveDown(_ sender: Any?) {
        if caretIsOnLastLine, onExitEdge?(.down, caretColumnOffset()) == true { return }
        super.moveDown(sender)
    }

    public override func moveUpAndModifySelection(_ sender: Any?) {
        // Selection does not span blocks, so at the edge it simply stops rather than silently
        // selecting into text the editor is not holding.
        if caretIsOnFirstLine { return }
        super.moveUpAndModifySelection(sender)
    }

    public override func moveDownAndModifySelection(_ sender: Any?) {
        if caretIsOnLastLine { return }
        super.moveDownAndModifySelection(sender)
    }

    /// `⌘↑` — the top of the page's text, not the top of this paragraph.
    public override func moveToBeginningOfDocument(_ sender: Any?) {
        if onExitEdge?(.pageStart, 0) == true { return }
        super.moveToBeginningOfDocument(sender)
    }

    /// `⌘↓` — the end of the page's text.
    public override func moveToEndOfDocument(_ sender: Any?) {
        if onExitEdge?(.pageEnd, 0) == true { return }
        super.moveToEndOfDocument(sender)
    }

    /// `Home`. The inline editor does not scroll, so the default would do nothing at all; the
    /// caret goes to the start of the paragraph being edited instead.
    public override func scrollToBeginningOfDocument(_ sender: Any?) {
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollRangeToVisible(selectedRange())
    }

    /// `End`, likewise: the end of the paragraph being edited.
    public override func scrollToEndOfDocument(_ sender: Any?) {
        let end = textStorage?.length ?? 0
        setSelectedRange(NSRange(location: end, length: 0))
        scrollRangeToVisible(selectedRange())
    }
}


