import Foundation
import CoreGraphics
import CoreText

// Rebuild the bundled synthetic document without downloading assets or using any user files.
struct Sample {
    let c: CGContext
    let ink = CGColor(red: 0.055, green: 0.112, blue: 0.21, alpha: 1)
    let blue = CGColor(red: 0.10, green: 0.33, blue: 0.84, alpha: 1)
    let muted = CGColor(red: 0.28, green: 0.36, blue: 0.47, alpha: 1)
    let light = CGColor(red: 0.77, green: 0.84, blue: 0.95, alpha: 1)
    let gold = CGColor(red: 1, green: 0.81, blue: 0.44, alpha: 1)

    static func make() throws -> Data {
        let bytes = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 640, height: 736)
        let consumer = CGDataConsumer(data: bytes)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        let sample = Sample(c: context)
        sample.phases()
        sample.curve()
        context.closePDF()
        return bytes as Data
    }

    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: CGColor,
              _ face: String = "HelveticaNeue", center: Bool = false, tracking: CGFloat = 0) {
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName(face as CFString, size, nil),
            .init(kCTForegroundColorAttributeName as String): color,
            .init(kCTKernAttributeName as String): tracking
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        let shift = center ? CTLineGetTypographicBounds(line, nil, nil, nil) / 2 : 0
        c.textPosition = CGPoint(x: x - shift, y: y)
        CTLineDraw(line, c)
    }

    func rule(_ y: CGFloat, _ x: CGFloat = 40, _ width: CGFloat = 560) {
        c.setFillColor(light)
        c.fill(CGRect(x: x, y: y, width: width, height: 0.8))
    }

    func header(_ title: String, _ intro: String, page: String) {
        c.beginPDFPage(nil)
        c.setFillColor(blue)
        c.fillEllipse(in: CGRect(x: 40, y: 682, width: 14, height: 14))
        text("NIGHT SKY    /    FIELD NOTES", 64, 685, 11, blue, "HelveticaNeue-Bold", tracking: 1.6)
        text("PLATE  " + page, 530, 685, 11, muted, "HelveticaNeue-Medium", tracking: 1)
        rule(664)
        text(title, 38, 603, 49, ink, "Georgia-Bold")
        text(intro, 40, 570, 16, muted)
        rule(65)
        text("EXTRACT & INTERACT", 40, 37, 10, muted, "HelveticaNeue-Bold", tracking: 1.2)
        text("Sample PDF     /     " + page, 495, 37, 11, muted)
    }

    func moon(_ phase: Int, at x: CGFloat, _ y: CGFloat) {
        c.saveGState()
        c.translateBy(x: x, y: y)
        let disk = CGRect(x: -39, y: -39, width: 78, height: 78)
        c.setFillColor(CGColor(red: 0.135, green: 0.201, blue: 0.32, alpha: 1))
        c.fillEllipse(in: disk)
        c.setStrokeColor(light.copy(alpha: 0.44)!)
        c.setLineWidth(0.6)
        c.strokeEllipse(in: disk)
        c.addEllipse(in: disk)
        c.clip()
        let angle = CGFloat(phase) * .pi / 4
        if phase > 0 {
            // Two elliptical arcs follow the illuminated limb and terminator.
            if phase > 4 { c.scaleBy(x: -1, y: 1) }
            for i in 0...160 {
                let a = CGFloat(i) * .pi / 160
                let p = CGPoint(x: 39 * sin(a), y: 39 * cos(a))
                if i == 0 { c.move(to: p) } else { c.addLine(to: p) }
            }
            for i in 0...160 {
                let a = CGFloat(160 - i) * .pi / 160
                c.addLine(to: CGPoint(x: cos(angle) * 39 * sin(a), y: 39 * cos(a)))
            }
            c.closePath()
            c.clip()
            c.setFillColor(CGColor(red: 1, green: 0.938, blue: 0.783, alpha: 1))
            c.fill(disk)
            c.setFillColor(CGColor(red: 0.645, green: 0.554, blue: 0.36, alpha: 0.14))
            for i in 0..<53 {
                let d = CGFloat(i % 10 == 0 ? 15 : 2 + (i % 5))
                c.fillEllipse(in: CGRect(x: CGFloat((i * 37) % 77) - 39,
                                         y: CGFloat((i * 19) % 71) - 39, width: d, height: d))
            }
        }
        c.restoreGState()
    }

    func phases() {
        header("Lunar phases", "Eight views of one lunar cycle from the Northern Hemisphere.", page: "01")
        c.setFillColor(ink)
        c.addPath(CGPath(roundedRect: CGRect(x: 40, y: 198, width: 560, height: 340),
                         cornerWidth: 15, cornerHeight: 15, transform: nil))
        c.fillPath()
        for i in 0..<148 {
            let x = CGFloat((i * 109) % 531) + 55
            let y = CGFloat((i * i * 23 + i * 3) % 299) + 224
            let d = i % 7 == 0 ? 2.0 : 1.0
            c.setFillColor(light.copy(alpha: i % 3 == 0 ? 0.24 : 0.5)!)
            c.fillEllipse(in: CGRect(x: x, y: y, width: d, height: d))
        }
        let names = ["New moon", "Waxing crescent", "First quarter", "Waxing gibbous",
                     "Full moon", "Waning gibbous", "Last quarter", "Waning crescent"]
        for i in 0..<8 {
            let x = CGFloat(122 + 132 * (i % 4))
            let y = CGFloat(464 - 157 * (i / 4))
            // Embed each moon as its own transparent PDF image so the sample exercises real discovery.
            let bitmap = CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8,
                                   bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.scaleBy(x: 5, y: 5)
            Sample(c: bitmap).moon(i, at: 40, 40)
            c.draw(bitmap.makeImage()!, in: CGRect(x: x - 40, y: y - 40, width: 80, height: 80))
            text(names[i], x, y - 65, 13, CGColor(gray: 1, alpha: 1), "HelveticaNeue-Medium", center: true)
            text(["0%", "15%", "50%", "85%", "100%", "85%", "50%", "15%"][i],
                 x, y - 84, 11, gold, "HelveticaNeue-Medium", center: true, tracking: 0.4)
        }
        text("01", 40, 155, 15, blue, "HelveticaNeue-Bold")
        text("The illuminated disk", 75, 155, 18, ink, "Georgia-Bold")
        text("The percentages show how much of the visible disk is lit in this simplified model.", 75, 127, 14, muted)
        text("Compare the two quarter moons. The illuminated side changes as the Moon orbits.", 75, 106, 14, muted)
        c.endPDFPage()
    }

    func curve() {
        header("Light over time", "Track the illuminated fraction from one new moon to the next.", page: "02")
        for i in 0...4 {
            let y = CGFloat(240 + 58 * i)
            rule(y, 102, 486)
            text("\(i * 25)%", 65, y - 4, 12, muted, "HelveticaNeue-Medium", center: true)
        }
        let curve = CGMutablePath()
        for i in 0...360 {
            let p = CGPoint(x: 102 + 486 * CGFloat(i) / 360, y: 356 - 116 * cos(.pi * CGFloat(i) / 180))
            if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
        }
        c.addPath(curve)
        c.setFillColor(blue.copy(alpha: 0.1)!)
        c.fillPath()
        c.addPath(curve)
        c.setLineWidth(3.5)
        c.setStrokeColor(blue)
        c.strokePath()
        for i in 0...4 {
            let x = 102 + CGFloat(i) * 121.5
            let y = CGFloat([240, 356, 472, 356, 240][i])
            c.setFillColor(ink)
            c.fillEllipse(in: CGRect(x: x - 5, y: y - 5, width: 10, height: 10))
            text(["New", "First quarter", "Full", "Last quarter", "New"][i], x, 214, 12, muted,
                 "HelveticaNeue-Medium", center: true)
        }
        text("02", 40, 155, 15, blue, "HelveticaNeue-Bold")
        text("From waxing to waning", 75, 155, 18, ink, "Georgia-Bold")
        text("The rising half of the curve shows the waxing Moon. The falling half shows the", 75, 127, 14, muted)
        text("waning Moon. The simple curve assumes a constant angular speed.", 75, 106, 14, muted)
        c.endPDFPage()
    }
}
