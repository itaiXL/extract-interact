import AppKit
import CoreText
import PDFKit
import ImageIO
import zlib
@testable import ExtractInteract

/// Builds small PDFs in memory so tests never depend on files on disk.
enum PDFFixture {
    /// 16:9 slide, the page shape the viewer is mostly used with.
    static let slideSize = CGSize(width: 720, height: 405)

    struct TextRun {
        var text: String
        /// Baseline origin in PDF coordinates (origin at the bottom-left of the page).
        var origin: CGPoint
        var fontSize: CGFloat = 18
        /// `.invisible` emits `3 Tr`, the mode a scanned page's OCR layer is drawn in.
        var renderingMode: CGTextDrawingMode = .fill
        /// Fill colour, emitted as an `rg` operator. `nil` leaves the default black.
        var color: CGColor? = nil

        init(
            _ text: String,
            at origin: CGPoint,
            fontSize: CGFloat = 18,
            renderingMode: CGTextDrawingMode = .fill,
            color: CGColor? = nil
        ) {
            self.text = text
            self.origin = origin
            self.fontSize = fontSize
            self.renderingMode = renderingMode
            self.color = color
        }
    }

    struct ImagePlacement {
        var image: CGImage
        /// Destination rectangle in PDF coordinates (origin at the bottom-left of the page).
        var rect: CGRect
        /// Non-stroking alpha the image is drawn with; below 1 it emits an ExtGState `/ca`.
        var alpha: CGFloat = 1.0
        /// Quarter turns counter-clockwise about the destination rect's centre.
        var quarterTurns: Int = 0
        /// Mirrors the image horizontally about the destination rect's centre.
        var mirrored: Bool = false
        /// A polygon, in PDF page coordinates, clipping this image; `nil` leaves it unclipped.
        var clipPolygon: [CGPoint]? = nil

        init(
            image: CGImage,
            rect: CGRect,
            alpha: CGFloat = 1.0,
            quarterTurns: Int = 0,
            mirrored: Bool = false,
            clipPolygon: [CGPoint]? = nil
        ) {
            self.image = image
            self.rect = rect
            self.alpha = alpha
            self.quarterTurns = quarterTurns
            self.mirrored = mirrored
            self.clipPolygon = clipPolygon
        }
    }

    /// A filled rectangle, used to place vector ink deliberately above or below the page's images.
    struct ShapeFill {
        var rect: CGRect
        var gray: CGFloat = 0.25
        /// `true` draws it after every image on the page, so it sits on top of them.
        var above: Bool

        init(rect: CGRect, gray: CGFloat = 0.25, above: Bool) {
            self.rect = rect
            self.gray = gray
            self.above = above
        }
    }

    struct Page {
        var text: [TextRun] = []
        var images: [ImagePlacement] = []
        var shapes: [ShapeFill] = []
    }

    static func makeData(pageSize: CGSize = slideSize, pages: [Page]) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            fatalError("Could not create a PDF drawing context")
        }

        for page in pages {
            context.beginPDFPage(nil)
            // Draw order is what gives the tests control over z-order: shapes below, then images,
            // then shapes above, then text.
            for shape in page.shapes where !shape.above {
                context.setFillColor(gray: shape.gray, alpha: 1.0)
                context.fill(shape.rect)
            }
            for placement in page.images {
                let needsState = placement.alpha < 1.0
                    || placement.quarterTurns != 0
                    || placement.mirrored
                    || placement.clipPolygon != nil
                if needsState { context.saveGState() }
                if placement.alpha < 1.0 { context.setAlpha(placement.alpha) }
                if let polygon = placement.clipPolygon, polygon.count >= 3 {
                    context.beginPath()
                    context.move(to: polygon[0])
                    for point in polygon.dropFirst() { context.addLine(to: point) }
                    context.closePath()
                    context.clip()
                }
                if placement.quarterTurns != 0 || placement.mirrored {
                    // Turn about the destination rect's centre so the drawn area stays put.
                    let rect = placement.rect
                    context.translateBy(x: rect.midX, y: rect.midY)
                    if placement.mirrored { context.scaleBy(x: -1, y: 1) }
                    context.rotate(by: CGFloat(placement.quarterTurns) * .pi / 2)
                    let swaps = (abs(placement.quarterTurns) % 2 == 1)
                    let drawW = swaps ? rect.height : rect.width
                    let drawH = swaps ? rect.width : rect.height
                    context.draw(
                        placement.image,
                        in: CGRect(x: -drawW / 2, y: -drawH / 2, width: drawW, height: drawH)
                    )
                } else {
                    context.draw(placement.image, in: placement.rect)
                }
                if needsState { context.restoreGState() }
            }
            for shape in page.shapes where shape.above {
                context.setFillColor(gray: shape.gray, alpha: 1.0)
                context.fill(shape.rect)
            }
            for run in page.text {
                let font = NSFont(name: "Helvetica", size: run.fontSize) ?? NSFont.systemFont(ofSize: run.fontSize)
                var attributes: [NSAttributedString.Key: Any] = [.font: font]
                // CTLineDraw takes its fill from the attributed string, so setting the context's
                // fill colour has no effect on glyphs. The colour has to be an attribute.
                if let color = run.color {
                    attributes[.foregroundColor] = NSColor(cgColor: color) ?? NSColor.black
                }
                let attributed = NSAttributedString(string: run.text, attributes: attributes)
                let line = CTLineCreateWithAttributedString(attributed)
                context.saveGState()
                context.setTextDrawingMode(run.renderingMode)
                context.textPosition = run.origin
                CTLineDraw(line, context)
                context.restoreGState()
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    static func makeDocument(pageSize: CGSize = slideSize, pages: [Page]) -> PDFDocument {
        guard let document = PDFDocument(data: makeData(pageSize: pageSize, pages: pages)) else {
            fatalError("Generated PDF data could not be opened")
        }
        return document
    }

    @MainActor
    static func makeInteractiveDocument(pageSize: CGSize = slideSize, pages: [Page]) -> PDFDocument {
        let doc = makeDocument(pageSize: pageSize, pages: pages)
        _ = PDFImageLayerStore.configureDocument(doc)
        return doc
    }

    /// A hand-written three-page PDF whose first page has two internal links: one to page 3 (`/Dest`)
    /// and one to page 2 (`/A` GoTo action). PDFKit cannot create links that it reads back itself,
    /// so this is the only way to get a file with real ones.
    ///
    /// - Parameter info: the file's information dictionary, written as PDF source, e.g.
    ///   `<< /Title (Lecture) /Keywords (a, b) >>`.
    /// - Parameter headings: top-level outline entries, pointing at pages 1, 2, 3, 1, … in turn. This is
    ///   an outline the file "came with", as opposed to one this app embedded.
    static func linkedDocumentData(info: String? = nil, headings: [String] = []) -> Data {
        var objects: [Int: String] = [:]
        objects[2] = "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>"
        let resources = "<< /Font << /F1 9 0 R >> >>"
        for (page, content) in [(3, 6), (4, 7), (5, 8)] {
            let annotations = page == 3 ? " /Annots [10 0 R 11 0 R]" : ""
            objects[page] = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources \(resources) /Contents \(content) 0 R\(annotations) >>"
        }
        for (number, text) in [(6, "Page one"), (7, "Page two"), (8, "Page three")] {
            let stream = "BT /F1 18 Tf 60 300 Td (\(text)) Tj ET"
            objects[number] = "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"
        }
        objects[9] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
        objects[10] = "<< /Type /Annot /Subtype /Link /Rect [60 100 160 120] /Border [0 0 0] /Dest [5 0 R /XYZ 0 405 0] >>"
        objects[11] = "<< /Type /Annot /Subtype /Link /Rect [60 140 160 160] /Border [0 0 0] /A << /S /GoTo /D [4 0 R /Fit] >> >>"

        var next = 12
        var trailerInfo = ""
        if let info {
            objects[next] = info
            trailerInfo = " /Info \(next) 0 R"
            next += 1
        }
        var catalogOutline = ""
        if !headings.isEmpty {
            let root = next
            let first = root + 1
            let last = root + headings.count
            objects[root] = "<< /Type /Outlines /First \(first) 0 R /Last \(last) 0 R /Count \(headings.count) >>"
            for (index, heading) in headings.enumerated() {
                let number = first + index
                let escaped = heading
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "(", with: "\\(")
                    .replacingOccurrences(of: ")", with: "\\)")
                var entry = "<< /Title (\(escaped)) /Parent \(root) 0 R /Dest [\(3 + index % 3) 0 R /XYZ 0 405 0]"
                if index > 0 { entry += " /Prev \(number - 1) 0 R" }
                if index < headings.count - 1 { entry += " /Next \(number + 1) 0 R" }
                objects[number] = entry + " >>"
            }
            catalogOutline = " /Outlines \(root) 0 R"
        }
        objects[1] = "<< /Type /Catalog /Pages 2 0 R\(catalogOutline) >>"

        var output = "%PDF-1.4\n"
        var offsets: [Int: Int] = [:]
        for number in objects.keys.sorted() {
            offsets[number] = output.utf8.count
            output += "\(number) 0 obj\n\(objects[number]!)\nendobj\n"
        }
        let xrefOffset = output.utf8.count
        output += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for number in objects.keys.sorted() {
            output += String(format: "%010d 00000 n \n", offsets[number]!)
        }
        output += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R\(trailerInfo) >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
        return Data(output.utf8)
    }

    /// The entries of a file's information dictionary as they are stored, read below PDFKit: text for
    /// a string, `/Name` for a name, `ARRAY[a|b]` for an array. PDFKit shows keywords as a list either
    /// way, so only this tells a standard `/Keywords (a, b)` from an array.
    static func rawInformation(at url: URL) -> [String: String] {
        guard let document = CGPDFDocument(url as CFURL), let info = document.info else { return [:] }
        var entries: [String: String] = [:]
        CGPDFDictionaryApplyBlock(info, { key, object, _ in
            let name = String(cString: key)
            switch CGPDFObjectGetType(object) {
            case .string:
                var string: CGPDFStringRef?
                if CGPDFObjectGetValue(object, .string, &string), let string, let text = CGPDFStringCopyTextString(string) {
                    entries[name] = text as String
                }
            case .name:
                var pointer: UnsafePointer<CChar>?
                if CGPDFObjectGetValue(object, .name, &pointer), let pointer {
                    entries[name] = "/" + String(cString: pointer)
                }
            case .array:
                var array: CGPDFArrayRef?
                var items: [String] = []
                if CGPDFObjectGetValue(object, .array, &array), let array {
                    for index in 0..<CGPDFArrayGetCount(array) {
                        var string: CGPDFStringRef?
                        if CGPDFArrayGetString(array, index, &string), let string, let text = CGPDFStringCopyTextString(string) {
                            items.append(text as String)
                        }
                    }
                }
                entries[name] = "ARRAY[" + items.joined(separator: "|") + "]"
            default:
                entries[name] = "other"
            }
            return true
        }, nil)
        return entries
    }

    /// A hand-written one-page PDF whose page has no content stream at all, which is legal for a blank page.
    static func pageWithoutContentsData() -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] >>",
        ]
        var output = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(output.utf8.count)
            output += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xrefOffset = output.utf8.count
        output += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets {
            output += String(format: "%010d 00000 n \n", offset)
        }
        output += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
        return Data(output.utf8)
    }

    /// The pages the links on page 1 point to, in annotation order (-1 for a link that leads nowhere).
    static func linkTargets(in document: PDFDocument) -> [Int] {
        (document.page(at: 0)?.annotations ?? []).filter { $0.type == "Link" }.map { link in
            let destination = link.destination ?? (link.action as? PDFActionGoTo)?.destination
            return destination?.page.map { document.index(for: $0) } ?? -1
        }
    }

    /// A PDF with restrictions. With only an owner password it opens freely but counts as protected;
    /// with a user password it cannot be read until unlocked.
    static func protectedData(pages: [Page], ownerPassword: String = "owner", userPassword: String? = nil) -> Data {
        var options: [AnyHashable: Any] = [PDFDocumentWriteOption.ownerPasswordOption: ownerPassword]
        if let userPassword = userPassword {
            options[PDFDocumentWriteOption.userPasswordOption] = userPassword
        }
        guard let data = makeDocument(pages: pages).dataRepresentation(options: options) else {
            fatalError("Could not create a protected PDF")
        }
        return data
    }

    /// A fresh, empty folder for tests that need real files. The caller removes it.
    static func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A deterministic, opaque, many-coloured image that reads as a real figure rather than a flat fill.
    static func photoLikeImage(width: Int = 240, height: Int = 160) -> CGImage {
        makeImage(width: width, height: height) { x, y in
            let red = UInt8(x * 255 / max(1, width - 1))
            let green = UInt8(y * 255 / max(1, height - 1))
            let blue: UInt8 = ((x / 8 + y / 8) % 2 == 0) ? 230 : 25
            return (red, green, blue)
        }
    }

    /// The same picture as a JPEG-backed image. Drawn into a PDF, Core Graphics stores it as a JPEG stream,
    /// which is how photos are embedded in most real slide decks.
    static func jpegBacked(_ image: CGImage) -> CGImage {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            fatalError("Could not create a JPEG encoder")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination),
              let provider = CGDataProvider(data: data),
              let jpeg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            fatalError("Could not create a JPEG-backed image")
        }
        return jpeg
    }

    /// A single-colour image, the kind slide templates use as a background fill.
    /// An image tagged Display P3, which embeds in a PDF as an `/ICCBased` colour space carrying the
    /// real profile. Its reds lie outside sRGB, so a wrong reinterpretation is measurable.
    static func wideGamutImage(width: Int = 64, height: Int = 64) -> CGImage {
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            fatalError("Could not create a Display P3 context")
        }
        for row in 0..<height {
            let t = CGFloat(row) / CGFloat(max(1, height - 1))
            let color = CGColor(colorSpace: p3, components: [0.95, 0.05 + 0.25 * t, 0.04, 1])
                ?? CGColor(gray: 0.5, alpha: 1)
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: row, width: width, height: 1))
        }
        guard let image = ctx.makeImage() else {
            fatalError("Could not render the Display P3 image")
        }
        return image
    }

    static func flatImage(width: Int = 240, height: Int = 160) -> CGImage {
        makeImage(width: width, height: height) { _, _ in (40, 90, 160) }
    }

    private static func makeImage(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (red, green, blue) = pixel(x, y)
                let offset = (y * width + x) * 4
                bytes[offset] = red
                bytes[offset + 1] = green
                bytes[offset + 2] = blue
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            fatalError("Could not create a test image")
        }
        return image
    }

    // MARK: - Adversarial Real-World PDF Fixtures

    private static func zlibDeflate(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data([0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01]) }
        let bound = compressBound(uLong(data.count))
        var out = Data(count: Int(bound))
        var destLen = bound
        let rc = out.withUnsafeMutableBytes { outRaw in
            data.withUnsafeBytes { srcRaw in
                compress2(
                    outRaw.bindMemory(to: Bytef.self).baseAddress!,
                    &destLen,
                    srcRaw.bindMemory(to: Bytef.self).baseAddress!,
                    uLong(data.count),
                    Z_DEFAULT_COMPRESSION
                )
            }
        }
        precondition(rc == Z_OK, "zlib compression failed")
        out.count = Int(destLen)
        return out
    }

    static func serializeClassicPDF(objects: [Int: Data], rootObjNum: Int, extraTrailerEntries: String = "") -> Data {
        var out = Data("%PDF-1.5\n".utf8)
        let maxObj = objects.keys.max() ?? 0
        var offsets: [Int: Int] = [:]
        for num in objects.keys.sorted() {
            offsets[num] = out.count
            out.append(Data("\(num) 0 obj\n".utf8))
            out.append(objects[num]!)
            out.append(Data("\nendobj\n".utf8))
        }
        let xrefOffset = out.count
        var xref = "xref\n0 \(maxObj + 1)\n0000000000 65535 f \n"
        for num in 1...maxObj {
            if let off = offsets[num] {
                xref += String(format: "%010d 00000 n \n", off)
            } else {
                xref += "0000000000 65535 f \n"
            }
        }
        out.append(Data(xref.utf8))
        out.append(Data("trailer\n<< /Size \(maxObj + 1) /Root \(rootObjNum) 0 R\(extraTrailerEntries) >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return out
    }

    /// Outline fixture whose items use `/A << /S /GoTo /D [...] >>` actions rather than `/Dest`.
    static func goToOutlineDocumentData(headings: [String]) -> Data {
        var objects: [Int: String] = [:]
        objects[2] = "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>"
        let resources = "<< /Font << /F1 9 0 R >> >>"
        for (page, content) in [(3, 6), (4, 7), (5, 8)] {
            objects[page] = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources \(resources) /Contents \(content) 0 R >>"
        }
        for (number, text) in [(6, "Page one"), (7, "Page two"), (8, "Page three")] {
            let stream = "BT /F1 18 Tf 60 300 Td (\(text)) Tj ET"
            objects[number] = "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"
        }
        objects[9] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"

        let root = 10
        let first = root + 1
        let last = root + headings.count
        objects[root] = "<< /Type /Outlines /First \(first) 0 R /Last \(last) 0 R /Count \(headings.count) >>"
        for (index, heading) in headings.enumerated() {
            let number = first + index
            let escaped = heading
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "(", with: "\\(")
                .replacingOccurrences(of: ")", with: "\\)")
            var entry = "<< /Title (\(escaped)) /Parent \(root) 0 R /A << /S /GoTo /D [\(3 + index % 3) 0 R /XYZ 0 405 0] >>"
            if index > 0 { entry += " /Prev \(number - 1) 0 R" }
            if index < headings.count - 1 { entry += " /Next \(number + 1) 0 R" }
            objects[number] = entry + " >>"
        }
        objects[1] = "<< /Type /Catalog /Pages 2 0 R /Outlines \(root) 0 R >>"

        var rawObjects: [Int: Data] = [:]
        for (k, v) in objects { rawObjects[k] = Data(v.utf8) }
        return serializeClassicPDF(objects: rawObjects, rootObjNum: 1)
    }

    /// 1-page PDF where `/Resources` references both `/Font` and `/ColorSpace` via indirect `N 0 R` objects.
    static func indirectFontAndColorSpaceData() -> Data {
        let cmap = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <20> <7E>
        endcodespacerange
        1 beginbfrange
        <20> <7E> <0020>
        endbfrange
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
        let contentStream = "q /CS1 cs 0.8000 0.1000 0.1000 scn BT /F1 18 Tf 1 0 0 1 60 300 Tm (Hello World) Tj ET Q"
        let widths = (32...122).map { _ in "500" }.joined(separator: " ")

        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources 4 0 R /Contents 5 0 R >>".utf8),
            4: Data("<< /Font 6 0 R /ColorSpace 7 0 R >>".utf8),
            5: Data("<< /Length \(contentStream.utf8.count) >>\nstream\n\(contentStream)\nendstream".utf8),
            6: Data("<< /F1 8 0 R >>".utf8),
            7: Data("<< /CS1 [/CalRGB << /WhitePoint [0.9505 1.0 1.089] >>] >>".utf8),
            8: Data("<< /Type /Font /Subtype /TrueType /BaseFont /Helvetica /FirstChar 32 /LastChar 122 /Widths [\(widths)] /Encoding /WinAnsiEncoding /ToUnicode 9 0 R >>".utf8),
            9: Data("<< /Length \(cmap.utf8.count) >>\nstream\n\(cmap)\nendstream".utf8)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    /// 1-page PDF using a Type0 `Identity-H` CIDFont where CIDs `3` ("A", width 450) and `4` ("B", width 500)
    /// differ sharply from `/DW 1000` and from their Unicode codepoints (65 and 66).
    static func cidSubsetMismatchWidthsData() -> Data {
        let cmap = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <0000> <FFFF>
        endcodespacerange
        2 beginbfchar
        <0003> <0041>
        <0004> <0042>
        endbfchar
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
        let contentStream = "BT /F1 20 Tf 1 0 0 1 60 300 Tm <00030004> Tj ET"
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(contentStream.utf8.count) >>\nstream\n\(contentStream)\nendstream".utf8),
            5: Data("<< /Type /Font /Subtype /Type0 /BaseFont /ABCDEF+CustomCID /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 7 0 R >>".utf8),
            6: Data("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ABCDEF+CustomCID /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 1000 /W [3 [450] 4 [500]] >>".utf8),
            7: Data("<< /Length \(cmap.utf8.count) >>\nstream\n\(cmap)\nendstream".utf8)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    /// 1-page hybrid-reference PDF (`/XRefStm` + compressed `/ObjStm` Page object + `/Filter /FlateDecode /DecodeParms [null]`).
    static func hybridXRefAndNullDecodeParmsData() -> Data {
        let compressedContent = zlibDeflate(Data("BT /F1 18 Tf 1 0 0 1 60 300 Tm (Hybrid XRef Text) Tj ET".utf8))
        let pageDictBody = Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>".utf8)
        let objStmHeader = "3 0 "
        var objStmRaw = Data(objStmHeader.utf8)
        let firstOffset = objStmRaw.count
        objStmRaw.append(pageDictBody)
        let compressedObjStm = zlibDeflate(objStmRaw)

        var obj4 = Data("<< /Filter /FlateDecode /DecodeParms [null] /Length \(compressedContent.count) >>\nstream\n".utf8)
        obj4.append(compressedContent)
        obj4.append(Data("\nendstream".utf8))

        var obj7 = Data("<< /Type /ObjStm /N 1 /First \(firstOffset) /Filter /FlateDecode /Length \(compressedObjStm.count) >>\nstream\n".utf8)
        obj7.append(compressedObjStm)
        obj7.append(Data("\nendstream".utf8))

        let classicObjects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            4: obj4,
            5: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            7: obj7
        ]

        var out = Data("%PDF-1.5\n".utf8)
        var offsets: [Int: Int] = [:]
        for num in classicObjects.keys.sorted() {
            offsets[num] = out.count
            out.append(Data("\(num) 0 obj\n".utf8))
            out.append(classicObjects[num]!)
            out.append(Data("\nendobj\n".utf8))
        }

        // Write 6 0 obj (/Type /XRef stream) indexing obj 3 as type 2 inside ObjStm 7 (index 0) and obj 6 as type 1
        let xrefStmOffset = out.count
        var entriesData = Data()
        func appendEntry(type: UInt8, f2: UInt32, f3: UInt8) {
            entriesData.append(type)
            var be = f2.bigEndian
            entriesData.append(Data(bytes: &be, count: 4))
            entriesData.append(f3)
        }
        appendEntry(type: 2, f2: 7, f3: 0) // obj 3 inside objStm 7 at index 0
        appendEntry(type: 1, f2: UInt32(xrefStmOffset), f3: 0) // obj 6 at xrefStmOffset

        let xrefStmDict = "<< /Type /XRef /Size 8 /Root 1 0 R /W [1 4 1] /Index [3 1 6 1] /Length \(entriesData.count) >>\nstream\n"
        out.append(Data("6 0 obj\n".utf8))
        out.append(Data(xrefStmDict.utf8))
        out.append(entriesData)
        out.append(Data("\nendstream\nendobj\n".utf8))

        let classicXRefOffset = out.count
        var xref = "xref\n0 3\n0000000000 65535 f \n"
        for num in 1...2 {
            xref += String(format: "%010d 00000 n \n", offsets[num]!)
        }
        xref += "4 2\n"
        for num in 4...5 {
            xref += String(format: "%010d 00000 n \n", offsets[num]!)
        }
        xref += "7 1\n" + String(format: "%010d 00000 n \n", offsets[7]!)
        out.append(Data(xref.utf8))
        out.append(Data("trailer\n<< /Size 8 /Root 1 0 R /XRefStm \(xrefStmOffset) >>\nstartxref\n\(classicXRefOffset)\n%%EOF\n".utf8))
        return out
    }

    /// 1-page PDF with a Type 3 font defining `/Differences [128 /bullet]` and `/CharProcs << /bullet 5 0 R >>`.
    static func type3DifferencesData() -> Data {
        let charProc = "500 0 0 0 500 500 d1 100 100 300 300 re f"
        let pageStream = "BT /F3 18 Tf 1 0 0 1 60 300 Tm <80> Tj ET"
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F3 4 0 R >> >> /Contents 6 0 R >>".utf8),
            4: Data("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 500 500] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /bullet 5 0 R >> /Encoding << /Type /Encoding /Differences [128 /bullet] >> /FirstChar 128 /LastChar 128 /Widths [500] >>".utf8),
            5: Data("<< /Length \(charProc.utf8.count) >>\nstream\n\(charProc)\nendstream".utf8),
            6: Data("<< /Length \(pageStream.utf8.count) >>\nstream\n\(pageStream)\nendstream".utf8)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    /// 1-channel DeviceGray image with no alpha channel (medical scan / radiograph fixture).
    static func grayImage(width: Int = 240, height: Int = 160, solidValue: UInt8? = nil) -> CGImage {
        var bytes = [UInt8](repeating: solidValue ?? 0, count: width * height)
        if solidValue == nil {
            for y in 0..<height {
                for x in 0..<width {
                    let v = (x * 7 + y * 13 + ((x / 12 + y / 12) % 2) * 90) & 0xFF
                    bytes[y * width + x] = UInt8(v)
                }
            }
        }
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: width,
                  space: graySpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            fatalError("Could not create a DeviceGray test image")
        }
        return image
    }

    /// Sharp opaque sRGB diagram with crisp 1 px lines and <= 8 distinct colors.
    static func sharpDiagramImage(width: Int = 320, height: Int = 220) -> CGImage {
        makeImage(width: width, height: height) { x, y in
            if x == 24 || y == height - 24 {
                return (0, 0, 0)
            }
            if y == 80 {
                return (230, 20, 20)
            }
            if x >= 160 && x <= 161 {
                return (20, 60, 230)
            }
            return (255, 255, 255)
        }
    }

    /// 1-page PDF containing a colorful transparent diagram XObject with a preblended `/Matte [1 1 1]`
    /// `/SMask` overlapped by slide text — must NOT be mistreated as a PowerPoint text drop shadow.
    static func matteDiagramPDFData(overlappingLabel: String = "Fig 1A") -> Data {
        let w = 160
        let h = 120
        var rgbBytes = [UInt8](repeating: 0, count: w * h * 3)
        var maskBytes = [UInt8](repeating: 255, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                rgbBytes[idx * 3] = UInt8((x * 11) & 0xFF)
                rgbBytes[idx * 3 + 1] = UInt8((y * 17) & 0xFF)
                rgbBytes[idx * 3 + 2] = UInt8(((x + y) * 23) & 0xFF)
                if x < 2 || y < 2 || x >= w - 2 || y >= h - 2 {
                    maskBytes[idx] = 0
                }
            }
        }
        let compMask = zlibDeflate(Data(maskBytes))
        let compRGB = zlibDeflate(Data(rgbBytes))

        let streamStr = "q 240 0 0 180 120 120 cm /Im1 Do Q\nBT /F1 16 Tf 1 0 0 1 150 200 Tm (\(overlappingLabel)) Tj ET"
        var obj6 = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceGray /BitsPerComponent 8 /Matte [1 1 1] /Filter /FlateDecode /Length \(compMask.count) >>\nstream\n".utf8)
        obj6.append(compMask)
        obj6.append(Data("\nendstream".utf8))

        var obj7 = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R /Filter /FlateDecode /Length \(compRGB.count) >>\nstream\n".utf8)
        obj7.append(compRGB)
        obj7.append(Data("\nendstream".utf8))

        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> /XObject << /Im1 7 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(streamStr.utf8.count) >>\nstream\n\(streamStr)\nendstream".utf8),
            5: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            6: obj6,
            7: obj7
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }
}

// MARK: - Real-world text layouts the in-place editor used to scramble

extension PDFFixture {

    /// Every printable ASCII character half an em wide, so positions in the tests are exact sums.
    private static var uniformWidths: String {
        "[" + Array(repeating: "500", count: 95).joined(separator: " ") + "]"
    }

    private static func simpleFont(_ baseFont: String) -> Data {
        Data("<< /Type /Font /Subtype /Type1 /BaseFont /\(baseFont) /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 126 /Widths \(uniformWidths) >>".utf8)
    }

    private static func contentStream(_ content: String) -> Data {
        Data("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream".utf8)
    }

    // MARK: PowerPoint printed through Acrobat: a portrait page shown landscape by /Rotate 90

    static let rotatedSlideTitle = "What is epilepsy"
    /// The body's lines in reading order. They stack along page +x, as on the real slide.
    static let rotatedSlideLines = ["Generalised epileptic", "seizure clonic", "Myoclonus sudden brief", "involuntary muscle"]
    /// Where each body line's baseline crosses page x, and where it starts along page y.
    static let rotatedSlideLineX: [CGFloat] = [220, 256, 298, 334]
    static let rotatedSlideLineStartY: CGFloat = 60
    static let rotatedSlideFontSize: CGFloat = 30
    /// The photo's rect in page space, drawn with a quarter-turn matrix like the original slide's.
    static let rotatedSlidePhotoRect = CGRect(x: 300, y: 450, width: 150, height: 200)

    /// A slide the way PowerPoint-to-PDF writes one: `/Rotate 90` on a portrait page, text drawn at
    /// `1 Tf` under a quarter-turn `Tm` scaled by the size, lines advanced with `TD`, and a photo
    /// placed with `0 h -w 0 x y cm`. The photo is 40x30 pixels, red on top and blue below, so its
    /// orientation can be read back from the pixels.
    static func rotatedSlideData() -> Data {
        let content = """
        BT /F1 1 Tf 0 44 -44 0 75 160 Tm (\(rotatedSlideTitle)) Tj ET
        BT /F1 1 Tf 0 30 -30 0 220 60 Tm (\(rotatedSlideLines[0])) Tj 0 -1.2 TD (\(rotatedSlideLines[1])) Tj 0 -1.4 TD (\(rotatedSlideLines[2])) Tj 0 -1.2 TD (\(rotatedSlideLines[3])) Tj ET
        q 0 200 -150 0 450 450 cm /Im1 Do Q
        """
        let width = 40, height = 30
        var pixels = Data(capacity: width * height * 3)
        for row in 0..<height {
            for _ in 0..<width {
                pixels.append(contentsOf: row < height / 2 ? [255, 0, 0] : [0, 0, 255])
            }
        }
        var image = Data("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length \(pixels.count) >>\nstream\n".utf8)
        image.append(pixels)
        image.append(Data("\nendstream".utf8))

        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Rotate 90 /Resources << /Font << /F1 4 0 R >> /XObject << /Im1 5 0 R >> >> /Contents 6 0 R >>".utf8),
            4: simpleFont("Helvetica"),
            5: image,
            6: contentStream(content)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    // MARK: Chrome / Skia: Type 3 fonts switching mid-word under a flipped matrix

    static let type3ParentLine = "Mediastinal fat or mass"
    static let type3ChildLine = "Physically pushes"
    /// Page-space baselines (the stream draws them flipped, as Skia does).
    static let type3ParentBaselineY: CGFloat = 285
    static let type3ChildBaselineY: CGFloat = 266.25
    static let type3ParentX: CGFloat = 77.84
    static let type3ChildX: CGFloat = 90.5
    static let type3FontSize: CGFloat = 9.75

    /// A Type 3 font holding every character of both lines, each a plain box half an em wide,
    /// with a `/ToUnicode` map so the text reads back.
    private static func type3Font(charProcStart: Int, characters: [Character]) -> (font: Data, procs: [Int: Data]) {
        var procs: [Int: Data] = [:]
        var charProcEntries: [String] = []
        var differences: [String] = []
        var cmapEntries: [String] = []
        let codes = characters.compactMap { $0.asciiValue }.map(Int.init).sorted()
        for (offset, code) in codes.enumerated() {
            let objNum = charProcStart + offset
            procs[objNum] = contentStream("500 0 d0 50 0 400 700 re f")
            charProcEntries.append("/g\(code) \(objNum) 0 R")
            differences.append("\(code) /g\(code)")
            cmapEntries.append(String(format: "<%02X> <%04X>", code, code))
        }
        let first = codes.first ?? 32, last = codes.last ?? 32
        let widths = (first...last).map { codes.contains($0) ? "500" : "0" }.joined(separator: " ")
        let cmap = """
        /CIDInit /ProcSet findresource begin 12 dict begin begincmap
        /CMapName /Adobe-Identity-UCS def /CMapType 2 def
        1 begincodespacerange <00> <FF> endcodespacerange
        \(cmapEntries.count) beginbfchar
        \(cmapEntries.joined(separator: "\n"))
        endbfchar endcmap CMapName currentdict /CMap defineresource pop end end
        """
        let cmapObj = charProcStart + codes.count
        procs[cmapObj] = contentStream(cmap)
        let font = Data("""
        << /Type /Font /Subtype /Type3 /FontBBox [0 0 500 700] /FontMatrix [0.001 0 0 0.001 0 0] \
        /CharProcs << \(charProcEntries.joined(separator: " ")) >> \
        /Encoding << /Type /Encoding /Differences [\(differences.joined(separator: " "))] >> \
        /FirstChar \(first) /LastChar \(last) /Widths [\(widths)] /ToUnicode \(cmapObj) 0 R >>
        """.utf8)
        return (font, procs)
    }

    /// One line drawn through two Type 3 fonts that alternate mid-word, with a child line below,
    /// under Skia's `1 0 0 -1` flip — the shape Chrome's "Save as PDF" writes.
    static func skiaType3Data() -> Data {
        let characters = Array(Set(type3ParentLine + type3ChildLine))
        let a = type3Font(charProcStart: 10, characters: characters)
        let b = type3Font(charProcStart: 200, characters: characters)
        let parentFlippedY = 405 - type3ParentBaselineY
        let childFlippedY = 405 - type3ChildBaselineY
        let size = type3FontSize
        let content = """
        q 1 0 0 -1 0 405 cm
        BT 1 0 0 -1 \(type3ParentX) \(parentFlippedY) Tm /T3a \(size) Tf (M) Tj /T3b \(size) Tf (edia) Tj /T3a \(size) Tf (stinal) Tj /T3b \(size) Tf ( fat or mass) Tj ET
        BT 1 0 0 -1 \(type3ChildX) \(childFlippedY) Tm /T3b \(size) Tf (Phys) Tj /T3a \(size) Tf (ically pushes) Tj ET
        Q
        """
        var objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /T3a 4 0 R /T3b 5 0 R >> >> /Contents 6 0 R >>".utf8),
            4: a.font,
            5: b.font,
            6: contentStream(content)
        ]
        objects.merge(a.procs) { first, _ in first }
        objects.merge(b.procs) { first, _ in first }
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    // MARK: Word: a bold label and its value on one baseline, a tab stop apart

    static let wordLabel = "exclusively in NEPTUN, ONLINE!"
    static let wordValue = "from 26 August 2026 8.00 AM"
    static let wordNextValue = "to 11 September 2026 11.00 PM"
    static let wordLabelX: CGFloat = 56.64
    static let wordValueX: CGFloat = 311.81
    static let wordBaselineY: CGFloat = 400
    static let wordNextBaselineY: CGFloat = 383

    /// Each run positioned absolutely with its own `Tm`, as Word writes them.
    static func wordTabStopData() -> Data {
        let content = """
        BT /F2 12 Tf 1 0 0 1 \(wordLabelX) \(wordBaselineY) Tm (\(wordLabel)) Tj ET
        BT /F1 12 Tf 1 0 0 1 \(wordValueX) \(wordBaselineY) Tm (\(wordValue)) Tj ET
        BT /F1 12 Tf 1 0 0 1 \(wordValueX) \(wordNextBaselineY) Tm (\(wordNextValue)) Tj ET
        """
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 6 0 R >>".utf8),
            4: simpleFont("Helvetica"),
            5: simpleFont("Helvetica-Bold"),
            6: contentStream(content)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }
}
