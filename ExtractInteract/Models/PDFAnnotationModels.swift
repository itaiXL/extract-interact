//
//  PDFAnnotationModels.swift
//  ExtractInteract
//
//  Created for Student Interactive Annotations & Notes.
//  Fully compliant with Apple PDFKit & ISO 32000 PDF Standard.
//

import Foundation
import AppKit
import PDFKit
import SwiftUI

/// Standard academic highlight colors matching Apple Preview.app
public enum StudentHighlightColor: String, CaseIterable, Identifiable, Codable, Sendable {
    case yellow = "Yellow"
    case green = "Green"
    case blue = "Blue"
    case pink = "Pink"
    case purple = "Purple"
    
    public var id: String { rawValue }
    
    public var swiftUIColor: Color {
        switch self {
        case .yellow: return Color.yellow
        case .green: return Color.green
        case .blue: return Color.blue
        case .pink: return Color.pink
        case .purple: return Color.purple
        }
    }
    
    /// High-fidelity translucent tint matching Preview.app's highlighter
    public var highlightNSColor: NSColor {
        switch self {
        case .yellow:
            return NSColor(srgbRed: 0.980392, green: 0.803922, blue: 0.352941, alpha: 1.0)
        case .green:
            return NSColor(srgbRed: 0.584314, green: 0.882353, blue: 0.443137, alpha: 1.0)
        case .blue:
            return NSColor(srgbRed: 0.407843, green: 0.776471, blue: 0.976471, alpha: 1.0)
        case .pink:
            return NSColor(srgbRed: 0.988235, green: 0.572549, blue: 0.658824, alpha: 1.0)
        case .purple:
            return NSColor(srgbRed: 0.784314, green: 0.611765, blue: 0.941176, alpha: 1.0)
        }
    }
    
    /// Opaque solid color for UI buttons, badges, note icons, and outlines matching Preview.app
    public var solidNSColor: NSColor {
        switch self {
        case .yellow: return NSColor(srgbRed: 0.980392, green: 0.803922, blue: 0.352941, alpha: 1.0)
        case .green: return NSColor(srgbRed: 0.584314, green: 0.882353, blue: 0.443137, alpha: 1.0)
        case .blue: return NSColor(srgbRed: 0.407843, green: 0.776471, blue: 0.976471, alpha: 1.0)
        case .pink: return NSColor(srgbRed: 0.988235, green: 0.572549, blue: 0.658824, alpha: 1.0)
        case .purple: return NSColor(srgbRed: 0.784314, green: 0.611765, blue: 0.941176, alpha: 1.0)
        }
    }
    
    /// Detects the closest student color from an existing PDFAnnotation's NSColor
    public static func closest(to color: NSColor?) -> StudentHighlightColor {
        guard let color = color?.usingColorSpace(.sRGB) else { return .yellow }
        let r = color.redComponent
        let g = color.greenComponent
        let b = color.blueComponent
        
        // RGB Dominance Matching
        if r > 0.7 && g > 0.7 && b < 0.6 { return .yellow }
        if g > r && g > b { return .green }
        // Detect Purple and Pink before pure Blue (purple/pink have both high red and high blue)
        if r > 0.55 && b > 0.5 && g < 0.75 {
            return (r > b + 0.12) ? .pink : .purple
        }
        if b > r && b > g { return .blue }
        if r > 0.7 && g < 0.6 { return .pink }
        return .yellow
    }
}

/// Markup style corresponding to PDFAnnotation types
public enum StudentMarkupStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case highlight = "Highlight"
    case underline = "Underline"
    case strikeOut = "Strikethrough"
    case note = "Sticky Note"
    case freeText = "Text Box"
    case ink = "Drawing / Pen"
    case shape = "Shape"
    case image = "Image"
    
    public var id: String { rawValue }
    
    public var iconName: String {
        switch self {
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikeOut: return "strikethrough"
        case .note: return "note.text"
        case .freeText: return "character.textbox"
        case .ink: return "pencil.tip"
        case .shape: return "square.and.circle"
        case .image: return "photo.on.rectangle"
        }
    }
    
    public var pdfSubtypeString: String {
        switch self {
        case .highlight: return "Highlight"
        case .underline: return "Underline"
        case .strikeOut: return "StrikeOut"
        case .note: return "Text"
        case .freeText: return "FreeText"
        case .ink: return "Ink"
        case .shape: return "Square"
        case .image: return "Stamp"
        }
    }
}

/// Represents an inspected annotation item for the student sidebar & popover
public struct StudentAnnotationRecord: Identifiable, Hashable {
    public var id: String
    public var pageIndex: Int
    public var style: StudentMarkupStyle
    public var color: StudentHighlightColor
    public var selectedText: String
    public var noteText: String
    public var date: Date
    public var rect: CGRect
    public weak var annotation: PDFAnnotation?
    public weak var page: PDFPage?
    
    public init(
        id: String = UUID().uuidString,
        pageIndex: Int,
        style: StudentMarkupStyle,
        color: StudentHighlightColor,
        selectedText: String = "",
        noteText: String = "",
        date: Date = Date(),
        rect: CGRect = .zero,
        annotation: PDFAnnotation? = nil,
        page: PDFPage? = nil
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.style = style
        self.color = color
        self.selectedText = selectedText
        self.noteText = noteText
        self.date = date
        self.rect = rect
        self.annotation = annotation
        self.page = page
    }
    
    public static func canonicalID(for annotation: PDFAnnotation, on pageIndex: Int) -> String {
        let annHash = String(UInt(bitPattern: ObjectIdentifier(annotation)), radix: 16)
        let typeStr = annotation.type ?? "Highlight"
        // An imported /Rect may lie beyond Int's range. Object identity still
        // distinguishes malformed annotations that have no representable origin.
        func coordinate(_ value: CGFloat) -> String {
            guard let number = Int(exactly: value.rounded(.towardZero)) else { return "invalid" }
            return String(number)
        }
        let origin = annotation.bounds.origin
        return "\(pageIndex)_\(coordinate(origin.x))_\(coordinate(origin.y))_\(typeStr)_\(annHash)"
    }
    
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(pageIndex)
    }
    
    public static func == (lhs: StudentAnnotationRecord, rhs: StudentAnnotationRecord) -> Bool {
        lhs.id == rhs.id &&
        lhs.pageIndex == rhs.pageIndex &&
        lhs.color == rhs.color &&
        lhs.style == rhs.style &&
        lhs.noteText == rhs.noteText &&
        lhs.selectedText == rhs.selectedText &&
        lhs.rect == rhs.rect
    }
}
