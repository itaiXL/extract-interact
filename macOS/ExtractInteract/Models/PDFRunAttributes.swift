//
//  PDFRunAttributes.swift
//  ExtractInteract
//
//  Carries what the PDF knew about a text run through the AppKit editor and back out again.
//

import AppKit
import Foundation

/// `NSAttributedString` models a font, a size and a colour. A PDF text run carries rather more:
/// which `/Font` resource drew it, its exact fractional size, the operator its colour was written
/// with, and its character and word spacing. None of that survives a round trip through
/// `NSFont` and `NSColor`.
///
/// These attributes ride along on the editor's string so the write-back can re-use the document's
/// own font and colour operator instead of inferring them from what AppKit happens to report.
/// Without them, a 15.984 pt Palatino run comes back as 16 pt Helvetica no matter how good the
/// write-back ladder is.
public extension NSAttributedString.Key {
    /// `PDFRunFontIdentity`: which font actually drew this text, and at what size.
    /// Dropped when the user explicitly changes the font, because their choice then wins.
    static let pdfFontIdentity = NSAttributedString.Key("app.extractinteract.pdfFontIdentity")

    /// `PDFRunTextState`: spacing and rise. Survives a font change, since it is not part of the
    /// font's identity.
    static let pdfTextState = NSAttributedString.Key("app.extractinteract.pdfTextState")

    /// `PDFColorSpec`: the fill in its original operator form.
    /// Dropped when the user explicitly changes the colour.
    static let pdfColorSpec = NSAttributedString.Key("app.extractinteract.pdfColorSpec")
}

/// Which font drew a run, and the size it was drawn at.
public struct PDFRunFontIdentity: Equatable {
    /// The `/Font` resource name on the page that drew this text.
    public let resourceName: String?
    /// The size as measured from the text matrix, unrounded — 15.984, not 16.
    public let fontSize: CGFloat
    public let isBold: Bool
    public let isItalic: Bool
    /// Base face before TextKit splits a line into script-specific fallbacks.
    public let shapingFontName: String?

    public init(resourceName: String?, fontSize: CGFloat, isBold: Bool, isItalic: Bool, shapingFontName: String? = nil) {
        self.resourceName = resourceName
        self.fontSize = fontSize
        self.isBold = isBold
        self.isItalic = isItalic
        self.shapingFontName = shapingFontName
    }
}

/// Text state in force when a run was drawn.
public struct PDFRunTextState: Equatable {
    public let charSpace: CGFloat
    public let wordSpace: CGFloat
    public let horizScale: CGFloat
    public let textRise: CGFloat

    public init(charSpace: CGFloat, wordSpace: CGFloat, horizScale: CGFloat, textRise: CGFloat) {
        self.charSpace = charSpace
        self.wordSpace = wordSpace
        self.horizScale = horizScale
        self.textRise = textRise
    }

    public static let `default` = PDFRunTextState(
        charSpace: 0, wordSpace: 0, horizScale: 1, textRise: 0
    )
}

public extension NSAttributedString {
    /// The PDF metadata at a character position, if it survived editing there.
    func pdfFontIdentity(at index: Int) -> PDFRunFontIdentity? {
        guard index >= 0, index < length else { return nil }
        return attribute(.pdfFontIdentity, at: index, effectiveRange: nil) as? PDFRunFontIdentity
    }

    func pdfTextState(at index: Int) -> PDFRunTextState? {
        guard index >= 0, index < length else { return nil }
        return attribute(.pdfTextState, at: index, effectiveRange: nil) as? PDFRunTextState
    }

    func pdfColorSpec(at index: Int) -> PDFColorSpec? {
        guard index >= 0, index < length else { return nil }
        return attribute(.pdfColorSpec, at: index, effectiveRange: nil) as? PDFColorSpec
    }
}

public extension NSMutableAttributedString {
    /// Drops the font identity over a range, which is what makes an explicit font change stick:
    /// the run no longer claims to be the document's font, so the write-back stops trying to
    /// re-use it and honours what the user picked instead.
    func clearPDFFontIdentity(in range: NSRange) {
        guard range.length > 0, range.upperBound <= length else { return }
        removeAttribute(.pdfFontIdentity, range: range)
    }

    /// Drops the colour operator over a range, so an explicitly chosen colour is written as that
    /// colour rather than as the operator the document originally used.
    func clearPDFColorSpec(in range: NSRange) {
        guard range.length > 0, range.upperBound <= length else { return }
        removeAttribute(.pdfColorSpec, range: range)
    }
}
