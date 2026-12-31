import Foundation
import PDFKit
import ImageIO
import UniformTypeIdentifiers

enum ReaderError: LocalizedError {
    case unreadable, locked, restricted, tooLarge, invalidRegion, rendering
    var errorDescription: String? {
        switch self {
        case .unreadable: "Choose a PDF with at least one readable page."
        case .locked: "This PDF is locked. Choose an unlocked copy."
        case .restricted: "The document owner has disabled copying."
        case .tooLarge: "Choose a PDF up to 100 MB for this preview."
        case .invalidRegion: "Drag a larger rectangle inside one page."
        case .rendering: "The selection couldn’t be rendered. Try a smaller area."
        }
    }
}

enum PDFInput {
    static let limit = 100_000_000

    static func document(_ bytes: Data) throws -> PDFDocument {
        guard bytes.count <= limit else { throw ReaderError.tooLarge }
        guard let pdf = PDFDocument(data: bytes) else { throw ReaderError.unreadable }
        guard !pdf.isLocked else { throw ReaderError.locked }
        guard pdf.pageCount > 0, pdf.page(at: 0) != nil else { throw ReaderError.unreadable }
        return pdf
    }

    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var failure: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { local in
            result = Result {
                let file = try FileHandle(forReadingFrom: local)
                defer { try? file.close() }
                var data = Data()
                while let block = try file.read(upToCount: 1_048_576), !block.isEmpty {
                    guard data.count + block.count <= limit else { throw ReaderError.tooLarge }
                    data.append(block)
                }
                return data
            }
        }
        if let failure { throw failure }
        guard let result else { throw ReaderError.unreadable }
        return try result.get()
    }
}

/// Fractions of the displayed, rotated crop box. Origin is the top left, as in UIKit.
struct Region: Sendable {
    let rect: CGRect
    static let page = Region(rect: CGRect(x: 0, y: 0, width: 1, height: 1))

    static func selection(_ drag: CGRect, in frame: CGRect) throws -> Region {
        let hit = drag.standardized.intersection(frame)
        guard !frame.isEmpty, !hit.isNull, hit.width >= 12, hit.height >= 12 else {
            throw ReaderError.invalidRegion
        }
        return Region(rect: CGRect(x: (hit.minX - frame.minX) / frame.width,
                                   y: (hit.minY - frame.minY) / frame.height,
                                   width: hit.width / frame.width, height: hit.height / frame.height))
    }
}

struct Extraction: Identifiable, Sendable {
    let id = UUID()
    let image: CGImage
    let size: CGSize
    let name: String

    static func render(_ bytes: Data, index: Int, region: Region, name: String) throws -> Extraction {
        // A background render uses its own PDFKit objects, never those displayed by PDFView.
        let pdf = try PDFInput.document(bytes)
        guard pdf.allowsCopying else { throw ReaderError.restricted }
        guard (0..<pdf.pageCount).contains(index), let page = pdf.page(at: index) else {
            throw ReaderError.unreadable
        }
        let box = page.bounds(for: .cropBox).size
        let rotated = page.rotation % 180 != 0
        let w = rotated ? box.height : box.width
        let h = rotated ? box.width : box.height
        let r = region.rect
        let area = CGRect(x: r.minX * w, y: (1 - r.maxY) * h, width: w * r.width, height: h * r.height)
        guard w.isFinite, h.isFinite, area.width >= 1, area.height >= 1,
              w <= 1_000_000, h <= 1_000_000 else { throw ReaderError.invalidRegion }

        // Limit a single bitmap to 8 million pixels and 4096 on either edge.
        let scale = min(3, 4096 / max(area.width, area.height),
                        sqrt(8_000_000 / (area.width * area.height)))
        let width = max(1, Int((area.width * scale).rounded(.down)))
        let height = max(1, Int((area.height * scale).rounded(.down)))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ReaderError.rendering
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
        context.translateBy(x: -area.minX, y: -area.minY)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { throw ReaderError.rendering }
        return Extraction(image: image, size: area.size, name: name)
    }

    func png() throws -> Data {
        let bytes = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
        else { throw ReaderError.rendering }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw ReaderError.rendering }
        return bytes as Data
    }

    /// Embed only the extracted pixels. A clip path over the source PDF would retain hidden content.
    func flattenedPDF() throws -> Data {
        let bytes = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: bytes),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { throw ReaderError.rendering }
        context.beginPDFPage(nil)
        context.draw(image, in: box)
        context.endPDFPage()
        context.closePDF()
        return bytes as Data
    }
}
