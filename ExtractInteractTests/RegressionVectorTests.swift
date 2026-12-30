import AppKit
import CoreText
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionVectorTests: XCTestCase {
    private let crop = CGRect(x: 48, y: 48, width: 192, height: 120)

    private func source(_ name: String) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 384, height: 216)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let c = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        c.beginPDFPage(nil)
        func label(_ text: String, _ x: CGFloat) {
            let line = NSAttributedString(string: text, attributes: [.font: NSFont(name: "Helvetica", size: 16)!])
            c.textPosition = CGPoint(x: x, y: 132)
            CTLineDraw(CTLineCreateWithAttributedString(line), c)
        }
        if name == "neighbors" {
            label("OUTSIDE", 258)
            c.draw(PDFFixture.photoLikeImage(), in: CGRect(x: 260, y: 54, width: 96, height: 64))
            c.fill(CGRect(x: 8, y: 20, width: 24, height: 140))
        }
        if name == "label" { label("Axis 42", 76) }
        if name == "mixed" {
            c.draw(PDFFixture.photoLikeImage(), in: CGRect(x: 128, y: 92, width: 96, height: 64))
        }
        if name == "background" {
            c.setFillColor(gray: 0.8, alpha: 1)
            c.fill(box)
        }
        c.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        c.fill(CGRect(x: 72, y: 68, width: 36, height: 48))
        c.setStrokeColor(red: 1, green: 0, blue: 0, alpha: 1)
        c.setLineWidth(3)
        let bar = CGRect(x: 148, y: 74, width: 64, height: 54)
        switch name {
        case "curve": c.strokeEllipse(in: bar)
        case "dash", "oddDash", "reset":
            c.setLineDash(phase: 2, lengths: name == "oddDash" ? [7, 3, 2] : [8, 4])
            c.stroke(bar)
            if name == "reset" {
                c.setLineDash(phase: 0, lengths: [])
                c.stroke(bar.insetBy(dx: 8, dy: 8))
            }
        case "edgeFill", "edgeStroke":
            let crossing = CGRect(x: 160, y: 90, width: 120, height: 38)
            if name == "edgeFill" { c.fill(crossing) } else { c.stroke(crossing) }
        case "clip":
            c.clip(to: bar.insetBy(dx: 12, dy: 8))
            c.fillEllipse(in: bar)
        case "alpha":
            c.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.4)
            c.fill(CGRect(x: 92, y: 80, width: 96, height: 60))
        case "gray":
            c.setFillColor(gray: 0.25, alpha: 1)
            c.fill(bar)
        case "cmyk":
            c.setFillColor(cyan: 0, magenta: 1, yellow: 0.5, black: 0, alpha: 1)
            c.fill(bar)
        default: break
        }
        c.endPDFPage()
        c.closePDF()
        return data as Data
    }

    func testVectorAvailabilityAndSnipFallback() throws {
        let vector = ["rgb", "gray", "curve", "background", "neighbors", "dash", "oddDash", "reset", "edgeFill"]
        let raster = ["label", "mixed", "clip", "alpha", "edgeStroke", "cmyk"]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VectorCorpus")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let extractor = NativePDFExtractor.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for name in vector + raster {
            let input = try source(name)
            try input.write(to: folder.appendingPathComponent(name + "-source.pdf"))
            let doc = try XCTUnwrap(PDFDocument(data: input))
            let page = try XCTUnwrap(doc.page(at: 0))
            let snip = extractor.snipImage(for: crop, on: page, pageIndex: 0, baseData: input)
            let pdf = snip.provenance == .vector
                ? extractor.extractVectorPDFSlice(from: page, pdfRect: crop) : nil
            XCTAssertEqual(pdf != nil, vector.contains(name), name)
            XCTAssertTrue(extractor.writeImageToPasteboard(snip.image, vectorPDFData: pdf,
                isVectorSource: pdf != nil, pdfPointSize: snip.image.size, stagingDirectory: folder.appendingPathComponent("Staging"),
                pasteboard: board))
            XCTAssertEqual(board.pasteboardItems?.first?.types.first, pdf == nil ? .png : .pdf, name)
            XCTAssertEqual(board.data(forType: .pdf), pdf)
            if let copy = board.data(forType: .pdf) {
                try copy.write(to: folder.appendingPathComponent(name + ".pdf"))
            }
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                let payload = try XCTUnwrap(board.data(forType: type))
                let rep = try XCTUnwrap(NSBitmapImageRep(data: payload))
                XCTAssertGreaterThanOrEqual(rep.pixelsWide, 576)
                XCTAssertEqual(rep.pixelsWide * 5, rep.pixelsHigh * 8)
                try payload.write(to: folder.appendingPathComponent(name + (type == .png ? ".png" : ".tiff")))
            }
        }
    }
}
