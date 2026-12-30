import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionEdgeTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EdgeCorpus")
    private let extractor = NativePDFExtractor.shared
    private let w = 153, h = 99

    private struct Sample {
        let name: String
        let model: String
        let bits: Int
        let mask: Int
        init(_ name: String, _ model: String, _ bits: Int, _ mask: Int = 0) {
            self.name = name
            self.model = model
            self.bits = bits
            self.mask = mask
        }
    }
    private let samples = [
        Sample("gray", "Gray", 8), Sample("graydeep", "Gray", 16),
        Sample("rgb", "RGB", 8), Sample("rgbdeep", "RGB", 16),
        Sample("cmyk", "CMYK", 8), Sample("cmykdeep", "CMYK", 16),
        Sample("masked", "RGB", 8, 8), Sample("maskdeep", "RGB", 8, 16),
        Sample("maskgray", "Gray", 8, 8), Sample("maskcmyk", "CMYK", 8, 8),
        Sample("inverse", "RGB", 8, 8), Sample("maskrgbdeep", "RGB", 16, 8)
    ]
    // Distinct colors and coverage on each side. Keep the low and high
    // bytes different so an accidental byte swap cannot pass as 8-bit.
    private let coverage = [0, 48, 128, 212, 255, 64, 170, 96, 255]
    private let tone = [35, 90, 218, 115, 245, 28, 161, 197, 60]

    private func sheet() -> Data {
        var objects = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8)
        ]
        func stream(_ dict: String, _ bytes: Data) -> Data {
            Data("<< \(dict) /Length \(bytes.count) >>\nstream\n".utf8) + bytes + Data("\nendstream".utf8)
        }
        func append(_ value: Int, _ bits: Int, to data: inout Data) {
            data.append(UInt8(value))
            if bits == 16 { data.append(value == 0 || value == 255 ? UInt8(value) : 117) }
        }
        let image = "/Type /XObject /Subtype /Image /Width \(w) /Height \(h)"
        var resources = "", draws = ""
        var next = 5
        for (index, sample) in samples.enumerated() {
            var colors = Data(), mask = Data()
            for y in 0..<h {
                for x in 0..<w {
                    let k = (y / 33) * 3 + x / 51
                    let channels = [tone[k], tone[(k+3)%9], tone[(k+5)%9], tone[(k+1)%9]/3]
                    let count = sample.model == "Gray" ? 1 : sample.model == "RGB" ? 3 : 4
                    for component in channels.prefix(count) { append(component, sample.bits, to: &colors) }
                    if sample.mask > 0 {
                        append(sample.name == "inverse" ? 255-coverage[k] : coverage[k], sample.mask, to: &mask)
                    }
                }
            }
            var dict = "\(image) /ColorSpace /Device\(sample.model) /BitsPerComponent \(sample.bits)"
            if sample.mask > 0 {
                let decode = sample.name == "inverse" ? " /Decode [1 0]" : ""
                objects[next] = stream("\(image) /ColorSpace /DeviceGray /BitsPerComponent \(sample.mask)\(decode)", mask)
                dict += " /SMask \(next) 0 R"
                next += 1
            }
            objects[next] = stream(dict, colors)
            resources += "/\(sample.name) \(next) 0 R "
            let x = 13 + (index % 4) * 180, y = 288 - (index / 4) * 135
            draws += "q \(w) 0 0 \(h) \(x) \(y) cm /\(sample.name) Do Q\n"
            next += 1
        }
        objects[3] = Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /XObject << \(resources)>> >> /Contents 4 0 R >>".utf8)
        objects[4] = stream("", Data(draws.utf8))
        return PDFFixture.serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let p = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: p, count: width*height*4))
    }

    private func check(_ sample: Sample, _ source: NSImage) throws {
        let base = try XCTUnwrap(source.resolvedCGImage())
        let name = sample.name
        print("QL_EDGE source", name, base.width, base.height, base.bitsPerComponent, base.colorSpace?.name as String? ?? "-")
        XCTAssertEqual([base.width,base.height], [w,h], name)
        guard base.width == w, base.height == h else { return }
        let native = try rgba(base)
        try Data(native).write(to: folder.appendingPathComponent(name + ".rgba"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for scale in [1,2,4] {
            var result = source
            if scale > 1 {
                let enlarged = try XCTUnwrap(PDFImageUpscaler.enlargeFigure(source, scale: CGFloat(scale), sharpening: nil))
                XCTAssertEqual(enlarged.method, .lanczos(sharpened: false))
                result = enlarged.image
            }
            let id = "\(name)-\(scale)"
            XCTAssertTrue(extractor.writeImageToPasteboard(result, stagingDirectory: folder.appendingPathComponent("Staging"),
                                                         pasteboard: board))
            XCTAssertNil(board.data(forType: .pdf))
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                let data = try XCTUnwrap(board.data(forType: type))
                let ext = type == .png ? "png" : "tiff"
                try data.write(to: folder.appendingPathComponent(id+"."+ext))
                let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
                XCTAssertEqual([cg.width,cg.height], [w*scale,h*scale], id)
                guard cg.width == w*scale, cg.height == h*scale else { continue }
                let pixels = try rgba(cg)
                var alphaError = 0, inkError = 0
                for y in [0, 49*scale, h*scale-1] {
                    for x in [0, 76*scale, w*scale-1] {
                        let k = (y/scale/33)*3 + x/scale/51
                        let a = sample.mask == 0 ? 255 : coverage[k]
                        let j = (y*cg.width+x)*4, i = ((y/scale)*w+x/scale)*4
                        alphaError = max(alphaError, abs(Int(pixels[j+3])-a))
                        for c in 0..<3 { inkError = max(inkError, abs(Int(pixels[j+c])-Int(native[i+c]))) }
                    }
                }
                print("QL_EDGE", id, ext, cg.bitsPerComponent, cg.colorSpace?.name as String? ?? "-", alphaError, inkError)
                XCTAssertLessThanOrEqual(alphaError, sample.mask == 0 ? 0 : 1, id+" "+ext)
                XCTAssertLessThanOrEqual(inkError, 3, id+" "+ext)
            }
        }
    }

    func testFigureEdgesAtNativeDoubleAndQuadrupleSize() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = sheet()
        try data.write(to: folder.appendingPathComponent("swatches.pdf"))
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(doc.page(at: 0))
        let spots = extractor.imageHotspots(for: page, pageIndex: 0)
        XCTAssertEqual(spots.count, samples.count)
        for sample in samples {
            guard let spot = spots.first(where: { $0.imageName == sample.name }),
                  let source = extractor.extractImage(for: spot, on: page) else {
                XCTFail("Missing image " + sample.name)
                continue
            }
            try check(sample, source)
        }
        withExtendedLifetime(doc) {}
    }

    private func directImage(_ name: String) throws -> CGImage {
        let doc = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: sheet() as CFData))))
        let page = try XCTUnwrap(doc.page(at: 1))
        return try XCTUnwrap(PDFImageScanner.extractNativeImage(from: page, imageName: name)?.resolvedCGImage())
    }

    private func checkOpaque16(_ image: CGImage) throws {
        guard image.alphaInfo != .none else { return }
        XCTAssertEqual(image.alphaInfo, .premultipliedLast)
        XCTAssertEqual(image.bitsPerPixel, 64)
        guard image.bitsPerPixel == 64 else { return }
        let data = try XCTUnwrap(image.dataProvider?.data)
        let p = try XCTUnwrap(CFDataGetBytePtr(data))
        for y in 0..<image.height {
            for x in 0..<image.width {
                let alpha = y*image.bytesPerRow + x*8 + 6
                if p[alpha] != 255 || p[alpha+1] != 255 {
                    return XCTFail("Nonopaque 16-bit coverage at \(x), \(y)")
                }
            }
        }
    }

    func testHighDepthIntegerSourcesPreservePrecisionAndOpaqueCoverage() throws {
        for name in ["graydeep", "rgbdeep"] {
            let original = try directImage(name)
            XCTAssertEqual(original.bitsPerComponent, 16)
            for scale in [2, 4] {
                let image = try XCTUnwrap(PDFImageUpscaler.lanczos(original, targetWidth: w*scale, targetHeight: h*scale))
                XCTAssertEqual(image.bitsPerComponent, 16)
                XCTAssertEqual(image.colorSpace?.model, original.colorSpace?.model)
                XCTAssertFalse(image.bitmapInfo.contains(.floatComponents), name)
                try checkOpaque16(image)
                let data = try XCTUnwrap(NSImage.encodeImageData(image, type: .tiff))
                let reader = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                let copy = try XCTUnwrap(CGImageSourceCreateImageAtIndex(reader, 0, nil))
                XCTAssertEqual(copy.bitsPerComponent, 16)
                XCTAssertFalse(copy.bitmapInfo.contains(.floatComponents), name)
            }
        }
    }

    func testResamplingTransparentEdgesProducesValidAssociatedColors() throws {
        for name in ["masked", "maskgray", "maskcmyk"] {
            let original = try directImage(name)
            for scale in [2, 4] {
                let image = try XCTUnwrap(PDFImageUpscaler.lanczos(original, targetWidth: w*scale, targetHeight: h*scale))
                XCTAssertEqual(image.alphaInfo, .premultipliedLast)
                XCTAssertEqual(image.bitsPerPixel, 32)
                let bytes = try XCTUnwrap(image.dataProvider?.data)
                let pixels = try XCTUnwrap(CFDataGetBytePtr(bytes))
                var invalid = 0
                for y in 0..<image.height {
                    for x in 0..<image.width {
                        let p = pixels + y * image.bytesPerRow + x * 4
                        if max(p[0],p[1],p[2]) > p[3] { invalid += 1 }
                    }
                }
                XCTAssertEqual(invalid, 0, name)
            }
        }
    }

    private func strip(bits: Int, mask: [UInt8], extra: String = "", rgb: [UInt8]? = nil) throws -> CGImage? {
        let header = "/Type /XObject /Subtype /Image /Width 5 /Height 2"
        func stream(_ fields: String, _ pixels: [UInt8]) -> Data {
            Data("<< \(header) \(fields) /Length \(pixels.count) >>\nstream\n".utf8) + Data(pixels) + Data("\nendstream".utf8)
        }
        let body = "q 100 0 0 40 10 10 cm /Strip Do Q"
        let data = PDFFixture.serializeClassicPDF(objects: [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 120 60] /Resources << /XObject << /Strip 5 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream".utf8),
            5: stream("/ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R", rgb ?? Array(repeating: 200, count: 30)),
            6: stream("/ColorSpace /DeviceGray /BitsPerComponent \(bits) \(extra)", mask)
        ], rootObjNum: 1)
        let doc = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: data as CFData))))
        let page = try XCTUnwrap(doc.page(at: 1))
        return PDFImageScanner.extractNativeImage(from: page, imageName: "Strip")?.resolvedCGImage()
    }

    func testPackedMasksRespectRowPaddingDecodeAndByteOrder() throws {
        let cases: [(Int, [UInt8], String, [Int])] = [
            (1, [0x58,0xa0], "", [0,255,0,255,255,255,0,255,0,0]),
            (2, [0x1b,0xc0,0xe4,0], "", [0,85,170,255,255,255,170,85,0,0]),
            (4, [0x01,0x2f,0x80,0xfe,0xd0,0x70], "/Decode [1 0]", [255,238,221,0,119,0,17,34,255,136]),
            (8, [0,255,128,50,200,0,255,128,50,200], "/Decode [0.2 0.8]", [51,204,128,81,171,51,204,128,81,171]),
            (16, [0,0,0,255,128,0,255,0,255,255,255,255,0,0,0,128,0,129,1,0], "",
             [0,1,128,254,255,255,0,0,1,1])
        ]
        for (bits, mask, decode, expected) in cases {
            let pixels = try rgba(XCTUnwrap(strip(bits: bits, mask: mask, extra: decode)))
            XCTAssertEqual(stride(from: 3, to: pixels.count, by: 4).map { Int(pixels[$0]) }, expected, "\(bits)")
        }
    }

    func testInvalidSoftMaskCannotSilentlyProduceOpaqueCopy() throws {
        XCTAssertNil(try strip(bits: 16, mask: [0,1,2]))
        XCTAssertNil(try strip(bits: 8, mask: Array(repeating: 128, count: 10), extra: "/Decode [1]"))
    }

    func testPreblendedWhiteMatteUsesDecodedAlphaOnce() throws {
        let values: [UInt8] = [0,64,128,192,255,255,192,128,64,0]
        // A red subject pre-blended against white has green and blue equal to 1-alpha.
        let rgb = values.flatMap { [UInt8(255), 255-$0, 255-$0] }
        for inverse in [false, true] {
            let extra = "/Matte [1 1 1]" + (inverse ? " /Decode [1 0]" : "")
            let bytes = inverse ? values.map { 255-$0 } : values
            let image = try XCTUnwrap(strip(bits: 8, mask: bytes, extra: extra, rgb: rgb))
            let actual = try rgba(image)
            XCTAssertEqual(actual, values.flatMap { [$0,0,0,$0] })
        }
    }

    func testSharpeningKeepsDepthAndColorModel() throws {
        let output = folder.appendingPathComponent("Sharpening")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for name in ["gray","graydeep","rgb","rgbdeep","cmyk","masked"] {
            let original = try directImage(name)
            let result = try XCTUnwrap(PDFImageUpscaler.lanczos(original, targetWidth: w*2,
                                                                targetHeight: h*2, sharpening: .subtle))
            XCTAssertEqual(result.colorSpace?.model, original.colorSpace?.model)
            XCTAssertEqual(result.bitsPerComponent, original.bitsPerComponent)
            let before = try rgba(original)
            let after = try rgba(result)
            let normal = try XCTUnwrap(PDFImageUpscaler.lanczos(original, targetWidth: w*2, targetHeight: h*2))
            let reference = try rgba(normal)
            let delta = stride(from: 3, to: after.count, by: 4).map { abs(Int(after[$0])-Int(reference[$0])) }.max()
            print("QL_EDGE sharpening", name, result.bitmapInfo.rawValue, "alpha delta", delta ?? -1)
            try XCTUnwrap(NSImage.encodeImageData(result, type: .png)).write(to: output.appendingPathComponent(name+".png"))
            try XCTUnwrap(NSImage.encodeImageData(result, type: .tiff)).write(to: output.appendingPathComponent(name+".tiff"))
            XCTAssertLessThanOrEqual(try XCTUnwrap(delta), 1, name)
            for (x,y) in [(0,0),(w-1,0),(76,0),(0,h-1),(w-1,h-1),(76,49)] {
                for c in 0...3 {
                    let i = (y*w+x)*4+c
                    let j = ((y*2)*w*2+x*2)*4+c
                    XCTAssertEqual(Int(before[i]), Int(after[j]), accuracy: c == 3 ? 0 : 2, name)
                }
            }
        }
    }

    func testSixteenBitGradientSurvivesBetweenEightBitSteps() throws {
        // A 1024-step ramp occupies less than five 8-bit gray levels.
        let ramp = (0..<1024).map { UInt16(31000+$0).bigEndian }
        let bytes = ramp.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let original = try XCTUnwrap(CGImage(width: 1024, height: 1, bitsPerComponent: 16, bitsPerPixel: 16,
            bytesPerRow: 2048, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: .byteOrder16Big, provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let scaled = try XCTUnwrap(PDFImageUpscaler.lanczos(original, targetWidth: 2048, targetHeight: 2))
        XCTAssertEqual(scaled.bitsPerPixel, 16)
        guard scaled.bitsPerPixel == 16 else { return }
        let data = try XCTUnwrap(scaled.dataProvider?.data)
        let p = try XCTUnwrap(CFDataGetBytePtr(data))
        let values = (0..<scaled.width).map { Int(p[2*$0]) + 256*Int(p[2*$0+1]) }
        XCTAssertGreaterThanOrEqual(Set(values).count, 1000)
        let error = values.enumerated().map { abs($0.element - (31000 + $0.offset/2)) }.max()
        XCTAssertLessThanOrEqual(try XCTUnwrap(error), 1)
    }

    func testGrayWithAlphaAndDirectCMYKUseIntegerOutput() throws {
        // A replacement image can also enter directly through ImageIO,
        // without passing through the PDF's DeviceCMYK or soft-mask paths.
        for bits in [8,16] {
            for gray in [true,false] {
                let channels: [UInt8] = gray ? [162,96] : [44,128,12,23]
                let unit = bits == 8 ? channels : channels.flatMap { [$0,$0] }
                let data = Data(Array(repeating: unit, count: w*h).joined())
                let space = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.genericCMYK)!
                let alpha: CGImageAlphaInfo = gray ? .last : .none
                let info = CGBitmapInfo(rawValue: alpha.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Big.rawValue : 0))
                let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: bits,
                    bitsPerPixel: bits*channels.count, bytesPerRow: w*unit.count, space: space, bitmapInfo: info,
                    provider: XCTUnwrap(CGDataProvider(data: data as CFData)), decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent))
                let expected = try rgba(image)
                let scaled = try XCTUnwrap(PDFImageUpscaler.lanczos(image, targetWidth: w*4, targetHeight: h*4))
                let actual = try rgba(scaled)
                print("QL_EDGE direct", gray ? "gray-alpha" : "CMYK", bits, scaled.bitmapInfo.rawValue,
                      Array(expected.prefix(4)), Array(actual.prefix(4)))
                XCTAssertEqual(scaled.bitsPerComponent, bits)
                XCTAssertFalse(scaled.bitmapInfo.contains(.floatComponents))
                if !gray && bits == 16 { try checkOpaque16(scaled) }
                for j in [0,(w*4-1)*4,actual.count-4,actual.count-16*w,actual.count/2] {
                    XCTAssertEqual(Int(actual[j+3]), gray ? 96 : 255)
                    for c in 0..<3 { XCTAssertEqual(Int(actual[j+c]), Int(expected[c]), accuracy: 3) }
                }
            }
        }
    }

    func testWideGamutAndDeepTranslucentSourcesPreserveProfile() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        for bits in [8,16] {
            let order: CGBitmapInfo = bits == 16 ? .byteOrder16Little : .byteOrder32Big
            let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: bits, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | order.rawValue))
            ctx.setFillColor(red: 0.8, green: 0.25, blue: 0.32, alpha: 0.4)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let image = try XCTUnwrap(ctx.makeImage())
            let expected = try rgba(image)
            let scaled = try XCTUnwrap(PDFImageUpscaler.lanczos(image, targetWidth: w*2+1, targetHeight: h*2-1))
            XCTAssertEqual(scaled.colorSpace?.name, space.name)
            XCTAssertEqual(scaled.bitsPerComponent, bits)
            let pixels = try rgba(scaled)
            for c in 0..<4 {
                let delta = stride(from: c, to: pixels.count, by: 4).map { abs(Int(pixels[$0])-Int(expected[c])) }.max()
                XCTAssertLessThanOrEqual(try XCTUnwrap(delta), 1)
            }
        }
    }
}
