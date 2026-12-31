import Foundation
import CoreGraphics

/// Quartz clips a PDF visually, but may keep the full page in the output stream.
/// Only replay simple contained paths into a new document. No source objects,
/// text, images, clipping paths or resource dictionaries cross the boundary.
/// The caller already has a high-resolution raster for unsupported artwork.
nonisolated enum FigureVectorExport {
    static func isolatedPaths(from clipped: Data, box: CGRect) -> Data? {
        guard clipped.count <= 32_000_000, box.width.isFinite, box.height.isFinite,
              box.width > 1, box.height > 1,
              let input = document(clipped), let page = input.page(at: 1),
              let dictionary = page.dictionary else { return nil }
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFDictionaryGetStream(dictionary, "Contents", &stream), let stream,
              let content = CGPDFStreamCopyData(stream, &format), format == .raw,
              CFDataGetLength(content) <= 1_000_000 else { return nil }
        let data = NSMutableData()
        var media = box
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let output = CGContext(consumer: consumer, mediaBox: &media, nil) else { return nil }
        output.beginPDFPage(nil)
        let valid = replay([UInt8](content as Data), in: output, box: box)
        output.endPDFPage()
        output.closePDF()
        // Validate against the intermediate page, including any omitted text,
        // images, masks and effects. A mismatch must keep the pixel fallback.
        guard valid, let clean = document(data as Data), let candidate = clean.page(at: 1),
              let lhs = pixels(page, box), let rhs = pixels(candidate, box),
              lhs == rhs else { return nil }
        return data as Data
    }

    private static func document(_ data: Data) -> CGPDFDocument? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGPDFDocument(provider)
    }

    private static func pixels(_ page: CGPDFPage, _ box: CGRect) -> Data? {
        let scale = min(3, 1536 / max(box.width, box.height))
        let w = Int(ceil(box.width * scale)), h = Int(ceil(box.height * scale))
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.drawPDFPage(page)
        guard let bytes = ctx.data else { return nil }
        return Data(bytes: bytes, count: w * h * 4)
    }

    /// Input is the single stream produced by our own Quartz drawing context.
    /// Unknown graphics operations fail closed. Omitted operators can never
    /// inject bytes into the new PDF, even if their operands contain PDF syntax.
    private static func replay(_ bytes: [UInt8], in ctx: CGContext, box: CGRect) -> Bool {
        var args = [CGFloat]()
        var dash: [CGFloat]?
        var depth = 0
        var painted = false
        var inText = false
        defer {
            ctx.beginPath()
            for _ in 0..<depth { ctx.restoreGState() }
        }
        func point(_ i: Int) -> CGPoint { CGPoint(x: args[i], y: args[i+1]) }
        for token in PDFContentStreamEditor.tokenizeContentStream(bytes) {
            if token.kind == .inlineImage { return false }
            if inText {
                if token.kind == .word && token.string(in: bytes) == "ET" { inText = false }
                continue
            }
            // Quartz writes a dash array followed by one phase and the d operator.
            // Accept only bounded numeric patterns. An empty array resets to solid.
            if token.kind == .array {
                guard dash == nil, args.isEmpty, token.range.count <= 512,
                      let value = token.string(in: bytes), value.last == "]" else { return false }
                var lengths = [CGFloat]()
                for part in value.dropFirst().dropLast().split(whereSeparator: { $0.isWhitespace }) {
                    guard lengths.count < 32, let n = Double(part), (0.01...100_000).contains(n) else { return false }
                    lengths.append(CGFloat(n))
                }
                dash = lengths
                continue
            }
            if token.kind == .name {
                guard dash == nil else { return false }
                continue
            }
            if let n = token.number(in: bytes) {
                guard args.count < 6, n.isFinite, abs(n) < 10_000_000 else { return false }
                args.append(n)
                continue
            }
            guard token.kind == .word, let op = token.string(in: bytes) else { return false }
            defer { args.removeAll(keepingCapacity: true) }
            if let lengths = dash {
                guard op == "d", args.count == 1, args[0] >= 0 else { return false }
                ctx.setLineDash(phase: args[0], lengths: lengths)
                dash = nil
                continue
            }
            switch op {
            case "q":
                guard depth < 64 else { return false }
                ctx.saveGState()
                depth += 1
            case "Q":
                guard depth > 0 else { return false }
                ctx.restoreGState()
                depth -= 1
            case "cm":
                guard args.count == 6, ctx.isPathEmpty else { return false }
                let t = CGAffineTransform(a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5])
                let combined = t.concatenating(ctx.ctm)
                guard [combined.a, combined.b, combined.c, combined.d, combined.tx, combined.ty]
                    .allSatisfy({ $0.isFinite && abs($0) < 10_000_000 }),
                      abs(combined.a * combined.d - combined.b * combined.c) > 0.00000001 else { return false }
                ctx.concatenate(t)
            case "BT": inText = true
            case "Do", "cs", "CS", "ri": break
            case "sc", "SC", "rg", "RG", "g", "G", "scn", "SCN":
                let stroke = op == op.uppercased()
                if args.count == 1 {
                    if stroke { ctx.setStrokeColor(gray: args[0], alpha: 1) }
                    else { ctx.setFillColor(gray: args[0], alpha: 1) }
                } else if args.count == 3 {
                    if stroke { ctx.setStrokeColor(red: args[0], green: args[1], blue: args[2], alpha: 1) }
                    else { ctx.setFillColor(red: args[0], green: args[1], blue: args[2], alpha: 1) }
                } else { return false }
            case "w":
                guard args.count == 1, args[0] >= 0 else { return false }
                ctx.setLineWidth(args[0])
            case "J", "j":
                guard args.count == 1, (0...2).contains(args[0]) else { return false }
                if op == "J" { ctx.setLineCap([.butt, .round, .square][Int(args[0])]) }
                else { ctx.setLineJoin([.miter, .round, .bevel][Int(args[0])]) }
            case "M":
                guard args.count == 1, args[0] >= 1 else { return false }
                ctx.setMiterLimit(args[0])
            case "re":
                guard args.count == 4 else { return false }
                ctx.addRect(CGRect(x: args[0], y: args[1], width: args[2], height: args[3]))
            case "m", "l":
                guard args.count == 2 else { return false }
                if op == "m" { ctx.move(to: point(0)) } else { ctx.addLine(to: point(0)) }
            case "c":
                guard args.count == 6 else { return false }
                ctx.addCurve(to: point(4), control1: point(0), control2: point(2))
            case "v", "y":
                guard args.count == 4 else { return false }
                ctx.addCurve(to: point(2), control1: op == "v" ? ctx.currentPointOfPath : point(0),
                             control2: op == "v" ? point(0) : point(2))
            case "h": ctx.closePath()
            case "W", "W*":
                // Quartz's crop is the page boundary. More restrictive
                // clipping must never expose partially hidden geometry.
                var clipCheck = CGRect.zero
                guard ctx.path?.isRect(&clipCheck) == true else { return false }
                guard clipCheck.applying(ctx.ctm).insetBy(dx: -0.001, dy: -0.001).contains(box) else { return false }
            case "n": ctx.beginPath()
            case "S", "s", "f", "F", "f*", "B", "B*", "b", "b*":
                let bounds = ctx.boundingBoxOfPath.applying(ctx.ctm)
                guard box.insetBy(dx: -0.001, dy: -0.001).contains(bounds) else {
                    // Intersect in page space so a bar crossing the crop keeps
                    // no off-page geometry. Cutting a stroke would change its ends.
                    var r = CGRect.zero
                    if ["f","F","f*"].contains(op), ctx.path?.isRect(&r) == true,
                       ctx.ctm.b == 0, ctx.ctm.c == 0 {
                        let visible = r.applying(ctx.ctm).intersection(box)
                        if !visible.isEmpty {
                            ctx.fill(visible.applying(ctx.ctm.inverted()))
                            painted = true
                        }
                    }
                    ctx.beginPath()
                    continue
                }
                if ["s","b","b*"].contains(op) { ctx.closePath() }
                switch op {
                case "s","S": ctx.strokePath()
                case "f","F": ctx.fillPath()
                case "f*": ctx.drawPath(using: .eoFill)
                case "b*","B*": ctx.drawPath(using: .eoFillStroke)
                default: ctx.drawPath(using: .fillStroke)
                }
                painted = true
            default: return false
            }
        }
        return painted && depth == 0 && !inText && dash == nil
    }
}
