import Foundation
import PDFKit
import ImageIO

@main
struct CoreChecks {
    static func main() async throws {
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        let data = try Sample.make()
        try data.write(to: out.appendingPathComponent("Night Sky.pdf"))
        if CommandLine.arguments.contains("--generate-sample") { return }
        try await DiscoveryChecks.run(out)
        let bundled = URL(fileURLWithPath: "../docs/Night Sky.pdf")
        let original = try Data(contentsOf: bundled)
        let source = try PDFInput.read(bundled)
        precondition(source == original)
        let pdf = try PDFInput.document(source)
        precondition(pdf.pageCount == 2)
        for index in 0..<2 {
            let sample = try Extraction.render(source, index: index, region: .page, name: "page")
            let preview = try sample.png()
            try preview.write(to: out.appendingPathComponent("page-\(index).png"))
            precondition(sample.image.width == 1920 && sample.image.height == 2208)
            let rebuilt = try Extraction.render(data, index: index, region: .page, name: "rebuilt")
            let check = try rebuilt.png()
            precondition(check == preview, "Sample and generator differ")
        }
        print("PASS both bundled sample pages match the generated source")

        let frame = CGRect(x: -48, y: 17, width: 600, height: 400)
        let drag = CGRect(x: 252, y: 217, width: -400, height: -240)
        let quarter = try Region.selection(drag, in: frame)
        precondition(quarter.rect == CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        print("PASS reverse drag, offscreen origin and clipping")
        for bad in [CGRect(x: 55, y: 45, width: 11, height: 35),
                    CGRect(x: 80, y: 20, width: 32, height: 0),
                    CGRect(x: 680, y: 20, width: 30, height: 40)] {
            do {
                _ = try Region.selection(bad, in: frame)
                fatalError("Accepted invalid area")
            } catch ReaderError.invalidRegion {}
        }
        print("PASS tiny, empty and out-of-page drags rejected")

        for rotation in [0, 90, 180, 270] {
            let bytes = testPage(rotation: rotation)
            let crop = try Extraction.render(bytes, index: 0, region: quarter, name: "test")
            let size = rotation % 180 == 0 ? CGSize(width: 120, height: 80) : CGSize(width: 80, height: 120)
            precondition(crop.size == size)
            precondition(crop.image.width == Int(size.width) * 3 && crop.image.height == Int(size.height) * 3)
            let expected = [0: 0xff0000, 90: 0x0000ff, 180: 0xffff00, 270: 0x00ff00][rotation]!
            try checkColor(crop.image, expected, "crop \(rotation)")
            let png = try crop.png()
            let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
            try checkColor(decoded, expected, "PNG \(rotation)")
            let flattened = try crop.flattenedPDF()
            let reopened = try PDFInput.document(flattened)
            precondition(reopened.pageCount == 1 && reopened.page(at: 0)?.bounds(for: .mediaBox).size == size)
            precondition((reopened.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let again = try Extraction.render(flattened, index: 0, region: .page, name: "roundtrip")
            try checkColor(again.image, expected, "PDF \(rotation)")
            print("PASS offset crop, rotation \(rotation)°, PNG and PDF round trips")
        }

        for index in [-1,2] {
            do {
                _ = try Extraction.render(source, index: index, region: .page, name: "invalid")
                fatalError("Accepted invalid index")
            } catch ReaderError.unreadable {}
        }
        do {
            _ = try PDFInput.document(Data("Not a document".utf8))
            fatalError("Accepted non-PDF")
        } catch ReaderError.unreadable {}
        let final = try Data(contentsOf: bundled)
        precondition(final == original)
        print("PASS invalid document and page indices rejected, input unchanged")
        let large = try Extraction.render(testPage(rotation: 0, box: "0 0 4000 3200"),
                                          index: 0, region: .page, name: "large")
        precondition(large.image.width * large.image.height <= 8_000_000 && large.image.width <= 4096)
        print("PASS large page respects pixel and edge limits")
    }

    static func checkColor(_ image: CGImage, _ expected: Int, _ label: String) throws {
        let c = CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 48,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 12))
        let p = c.data!.assumingMemoryBound(to: UInt8.self)
        for y in 1..<11 {
            for x in 1..<11 {
                let offset = 4 * (x + 12 * y)
                for i in 0..<3 {
                    let target = (expected >> (16 - i * 8)) & 255
                    if abs(Int(p[offset + i]) - target) > 5 {
                        throw NSError(domain: "Color check", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "\(label) pixel \(x),\(y) channel \(i) expected \(target), got \(p[offset+i])"])
                    }
                }
            }
        }
    }

    // Four distinct quadrants in a nonzero crop box. The viewer's top-left changes with /Rotate.
    static func testPage(rotation: Int, box: String = "20 30 260 190") -> Data {
        let paint = """
        0 0 0 rg 0 0 4000 3200 re f
        1 0 0 rg 20 110 120 80 re f
        0 1 0 rg 140 110 120 80 re f
        0 0 1 rg 20 30 120 80 re f
        1 1 0 rg 140 30 120 80 re f
        """
        let items = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 4000 3200] /CropBox [\(box)] /Rotate \(rotation) /Resources << >> /Contents 4 0 R >>",
            "<< /Length \(paint.utf8.count) >>\nstream\n\(paint)\nendstream"
        ]
        var pdf = "%PDF-1.4\n"
        var offsets = ""
        for (i, object) in items.enumerated() {
            offsets += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let start = pdf.utf8.count
        pdf += "xref\n0 5\n0000000000 65535 f \n\(offsets)trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        return Data(pdf.utf8)
    }
}
