import Foundation
import PDFKit
import UniformTypeIdentifiers

/// A drag must retain the original input even if the reader changes pages or opens another PDF.
struct Figure: Identifiable, Sendable {
    let source: Data
    let spot: Hotspot
    let bounds: CGRect
    let region: Region
    let number: Int
    let isolated: Bool

    var id: UUID { spot.id }
    var name: String { "Page \(spot.pageIndex + 1) – Figure \(number)" }

    static func discover(in document: PDFDocument, source: Data, index: Int) -> [Figure] {
        guard document.allowsCopying, (0..<document.pageCount).contains(index),
              let page = document.page(at: index), let ref = page.pageRef else { return [] }
        let media = page.bounds(for: .mediaBox)
        let crop = page.bounds(for: .cropBox)
        let scanner = PDFImageScanner()
        let spots = scanner.scanImageHotspots(for: ref, page: page, pageIndex: index, mediaBox: media)
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        var figures: [Figure] = []
        for spot in spots {
            let box = spot.pdfRect(in: media).intersection(crop)
            guard let region = Region.figure(box, crop: crop, rotation: page.rotation) else { continue }
            // Only use original pixels for a whole, upright, fully visible placement.
            // An image stream can include material the PDF author deliberately cropped away.
            var isolated = false
            if page.rotation == 0, spot.sliceNames == nil, let key = spot.imageName,
               let placement = scanner.rawImages.first(where: {
                   $0.drawIndex == spot.drawIndex && $0.name == key && $0.formPath == (spot.formPath ?? [])
               }), placement.isAxisAlignedUpright, placement.clipIsExact,
               placement.clipPaths.allSatisfy({ $0.path.isRect(nil) }),
               placement.unclippedRect == placement.rect, crop.contains(placement.rect),
               !placement.hasCompositedState, placement.fillAlpha == 1,
               placement.rawWidth <= 4096, placement.rawHeight <= 4096,
               !page.annotations.contains(where: { $0.bounds.intersects(box) }) {
                isolated = true
            }
            figures.append(Figure(source: source, spot: spot, bounds: box, region: region,
                                  number: figures.count + 1, isolated: isolated))
        }
        return figures
    }

    func extract() throws -> Extraction {
        if isolated, let key = spot.imageName {
            let document = try PDFInput.document(source)
            guard document.allowsCopying else { throw ReaderError.restricted }
            if let page = document.page(at: spot.pageIndex), let ref = page.pageRef,
               let image = PDFImageScanner.extractNativeImage(from: ref, imageName: key,
                                                              formPath: spot.formPath) {
                return Extraction(image: image, size: bounds.size, name: name)
            }
        }
        return try Extraction.render(source, index: spot.pageIndex, region: region, name: name)
    }

    /// Advertise only the figure as an image. Never attach the PDF, URL or a private file reference.
    func provider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name + ".png"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
            // NSItemProvider's completion is invoked once on the rendering queue.
            let completion = reply
            DispatchQueue.global(qos: .userInitiated).async {
                do { completion(try self.extract().png(), nil) }
                catch { completion(nil, error) }
            }
            return nil
        }
        return provider
    }
}

extension Region {
    static func figure(_ bounds: CGRect, crop: CGRect, rotation: Int) -> Region? {
        let hit = crop.intersection(bounds)
        guard crop.width > 0, crop.height > 0, !hit.isNull, hit.width >= 1, hit.height >= 1 else { return nil }
        let x = (hit.minX - crop.minX) / crop.width, y = (crop.maxY - hit.maxY) / crop.height
        let w = hit.width / crop.width, h = hit.height / crop.height
        let r: CGRect
        switch (rotation % 360 + 360) % 360 {
        case 0:   r = CGRect(x: x, y: y, width: w, height: h)
        case 90:  r = CGRect(x: 1 - y - h, y: x, width: h, height: w)
        case 180: r = CGRect(x: 1 - x - w, y: 1 - y - h, width: w, height: h)
        case 270: r = CGRect(x: y, y: 1 - x - w, width: h, height: w)
        default: return nil
        }
        return Region(rect: r.intersection(Region.page.rect))
    }
}

/// Owns one private document per reader, serializing PDFKit scans and bounding cached results.
actor Discovery {
    private let data: Data
    private var document: PDFDocument?
    private var pages: [Int: [Figure]] = [:]
    private let previews = NSCache<NSUUID, CGImage>()

    init(_ data: Data) {
        self.data = data
        previews.countLimit = 32
    }

    func figures(on index: Int) -> [Figure] {
        guard !Task.isCancelled else { return [] }
        if let cached = pages[index] { return cached }
        if document == nil { document = try? PDFInput.document(data) }
        guard let document else { return [] }
        let figures = Figure.discover(in: document, source: data, index: index)
        if pages.count >= 8, let victim = pages.keys.max(by: { abs($0 - index) < abs($1 - index) }) {
            pages[victim] = nil
        }
        pages[index] = figures
        return figures
    }

    func thumbnail(for figure: Figure) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let current = previews.object(forKey: figure.id as NSUUID) { return current }
        return autoreleasepool {
            guard let raw = try? figure.extract().image else { return nil }
            let factor = min(1, 320 / CGFloat(max(raw.width, raw.height)))
            let width = max(1, Int(CGFloat(raw.width) * factor))
            let height = max(1, Int(CGFloat(raw.height) * factor))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(raw, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let image = context.makeImage() else { return nil }
            previews.setObject(image, forKey: figure.id as NSUUID)
            return image
        }
    }
}
