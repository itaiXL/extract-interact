import Foundation
import PDFKit
import ImageIO
import UniformTypeIdentifiers

enum DiscoveryChecks {
    static func sample(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: "../docs/" + name + ".pdf"))
    }

    static func received(_ item: NSItemProvider) async throws -> Data {
        precondition(item.registeredTypeIdentifiers == [UTType.png.identifier])
        precondition(item.suggestedName?.hasSuffix(".png") == true)
        return try await withCheckedThrowingContinuation { continuation in
            item.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ReaderError.rendering) }
            }
        }
    }

    static func decode(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ReaderError.rendering }
        return image
    }

    static func difference(_ a: CGImage, _ b: CGImage) -> Double {
        func rgba(_ image: CGImage) -> [UInt8] {
            let c = CGContext(data: nil, width: 512, height: 267, bitsPerComponent: 8, bytesPerRow: 2048,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: 512, height: 267))
            return Array(UnsafeBufferPointer(start: c.data!.assumingMemoryBound(to: UInt8.self), count: 2048 * 267))
        }
        let x = rgba(a), y = rgba(b)
        return Double(zip(x,y).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(x.count)
    }

    static func run(_ out: URL) async throws {
        let bytes = try sample("Volcano")
        let discovery = Discovery(bytes)
        let volcano = await discovery.figures(on: 0)
        precondition(volcano.count == 1 && volcano[0].isolated)
        let item = volcano[0].provider()
        let png = try await received(item)
        try png.write(to: out.appendingPathComponent("Volcano-drop.png"))
        let drag = try decode(png)
        precondition(drag.width == 1920 && drag.height == 1000)
        print("PASS drag provider offers a single 1920 × 1000 PNG")

        let expected = try decode(Data(contentsOf: URL(fileURLWithPath: "../docs/assets/volcano-figure.png")))
        let area = try Extraction.render(bytes, index: 0, region: volcano[0].region, name: "labelled")
        try area.png().write(to: out.appendingPathComponent("Volcano-area.png"))
        let error = difference(drag, expected)
        let labels = difference(area.image, expected)
        print("Volcano mean absolute differences", error, labels)
        precondition(error < 3 && labels > error + 0.3)
        print("PASS isolated output matches the Mac reference more closely than the labelled page crop")

        let figures = Discovery(try sample("Figures"))
        let first = await figures.figures(on: 0)
        let second = await figures.figures(on: 1)
        let cached = await figures.figures(on: 0)
        precondition(first.count == 2 && second.count == 1 && cached.map(\.id) == first.map(\.id))
        let photo = try first.first { $0.isolated }!.extract()
        let graph = try first.first { $0.spot.isVectorGraphic }!.extract()
        precondition(photo.image.width == 460 && photo.image.height == 280 && graph.image.width > 800)
        let next = try await received(second[0].provider())
        let old = try await received(item)
        precondition(next != png && old == png)
        print("PASS photo and chart discovery, stable cached pages and payload after page switch")

        let moons = Discovery(try sample("Night Sky"))
        let phases = await moons.figures(on: 0)
        let curve = await moons.figures(on: 1)
        precondition(phases.count == 8 && curve.count == 1)
        for figure in phases {
            let image = try await decode(received(figure.provider()))
            precondition(image.width == 400 && image.height == 400)
        }
        print("PASS eight lunar image drops and second-page curve")

        let crop = CGRect(x: 20, y: 30, width: 240, height: 160)
        let rect = CGRect(x: 0, y: 110, width: 140, height: 90)
        for (angle, x, y) in [(0,0.0,0.0),(90,0.5,0.0),(180,0.5,0.5),(270,0.0,0.5)] {
            let region = Region.figure(rect, crop: crop, rotation: angle)
            precondition(region?.rect == CGRect(x: x, y: y, width: 0.5, height: 0.5))
        }
        precondition(Region.figure(CGRect(x: 5, y: 5, width: 2, height: 2), crop: crop, rotation: 0) == nil)
        print("PASS discovered regions respect page rotation, offset and crop boundaries")

        let bad = await discovery.figures(on: -1)
        let empty = await Discovery(CoreChecks.testPage(rotation: 0)).figures(on: 0)
        let thumbnail = await discovery.thumbnail(for: volcano[0])
        precondition(bad.isEmpty && empty.isEmpty && thumbnail?.width == 320)
        print("PASS empty discovery and bounded preview")
    }
}
