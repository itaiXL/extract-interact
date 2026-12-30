import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Drag File Promise Provider (Native Finder/Desktop & Image Drops)

/// File-promise + lazy PNG/TIFF provider for drag-and-drop onto Finder, Desktop, Notes, and web apps.
/// Avoids blocking `@MainActor` with eager PNG compression or `$TMPDIR` disk writes on drag initiation.
nonisolated internal final class ImageDragPromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    private(set) var vectorPDF: Data?
    var cgImage: CGImage?
    var fallbackPNGData: Data?
    var preferredFileName: String = "extracted_image.png"
    /// True density of `cgImage` in DPI, so a figure dragged to Finder keeps its real physical size.
    var dpi: Double?

    override init() {
        super.init()
    }

    convenience init(delegate: NSFilePromiseProviderDelegate, image: NSImage, preferredFileName: String, vectorPDF: Data? = nil) {
        self.init(fileType: (vectorPDF == nil ? UTType.png : UTType.pdf).identifier, delegate: delegate)
        self.vectorPDF = vectorPDF
        self.cgImage = image.resolvedCGImage()
        self.fallbackPNGData = (self.cgImage == nil) ? image.pngData() : nil
        self.dpi = self.cgImage.flatMap {
            NSImage.encodedDPI(pixelWidth: $0.width, pointWidth: image.size.width)
        }
        self.preferredFileName = vectorPDF == nil ? preferredFileName :
            (preferredFileName as NSString).deletingPathExtension + ".pdf"
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + (vectorPDF == nil ? [.png, .tiff] : [.pdf, .png, .tiff])
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type == .png || type == .tiff || (type == .pdf && vectorPDF != nil) {
            return .promised
        }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .pdf, let vectorPDF { return vectorPDF }
        if type == .png {
            return encodedPNGData()
        }
        if type == .tiff {
            if let cg = cgImage {
                return NSImage.encodeImageData(cg, type: .tiff, dpi: dpi)
            }
            if let png = fallbackPNGData,
               let src = CGImageSourceCreateWithData(png as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                return NSImage.encodeImageData(cg, type: .tiff, dpi: dpi)
            }
            return nil
        }
        return super.pasteboardPropertyList(forType: type)
    }

    func encodedPNGData() -> Data? {
        if let fallbackPNGData { return fallbackPNGData }
        guard let cg = cgImage else { return nil }
        return NSImage.encodeImageData(cg, type: .png, dpi: dpi)
    }
}


