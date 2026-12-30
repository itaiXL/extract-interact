import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import zlib
@testable import ExtractInteract

/// Deterministic adversarial PDF fixture builder covering every real-world layout and regression
/// uncovered in the codebase audit (embedded /FontFile2 subsets, overlapping full-page + inner
/// figures, /Rotate 90 slides + Form XObjects, Chrome/Skia Type 3 + flipped CTM + superscripts,
/// Word same-row tab stops, Hebrew RTL, scanned 3 Tr OCR + 16-bit images, and extensionless PDFs).
enum RealWorldFixtureBuilder {

    // MARK: - Classic PDF Serialization Helpers

    static func zlibDeflate(_ data: Data) -> Data {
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

    private static func appendUInt16BE(_ data: inout Data, _ v: UInt16) {
        var be = v.bigEndian
        data.append(Data(bytes: &be, count: 2))
    }

    private static func appendInt16BE(_ data: inout Data, _ v: Int16) {
        appendUInt16BE(&data, UInt16(bitPattern: v))
    }

    private static func appendUInt32BE(_ data: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        data.append(Data(bytes: &be, count: 4))
    }

    private static func appendInt32BE(_ data: inout Data, _ v: Int32) {
        appendUInt32BE(&data, UInt32(bitPattern: v))
    }

    /// Builds a valid, self-contained minimal TrueType SFNT (`cmap` + `glyf` + `head` + `hhea` + `hmtx` + `loca` + `maxp` + `name` + `post`)
    /// containing real outlines ONLY for `includedScalars` (missing every other glyph like `Q`, `V`, `X`, `Z`, `7`, `8`, `9`).
    static func minimalSubsetTrueTypeData(includedScalars: [UnicodeScalar], familyName: String = "SubsetFixtureSans") -> Data {
        let sorted = Array(Set(includedScalars.map(\.value))).sorted()
        let numGlyphs = UInt16(1 + sorted.count) // glyph 0 = .notdef, 1...N = sorted

        // Simple rectangular glyph contour for each included glyph; .notdef = empty
        func rectGlyphBytes(width: Int16) -> Data {
            var g = Data()
            appendInt16BE(&g, 1) // numberOfContours
            appendInt16BE(&g, 60) // xMin
            appendInt16BE(&g, 0) // yMin
            appendInt16BE(&g, width - 60) // xMax
            appendInt16BE(&g, 700) // yMax
            appendUInt16BE(&g, 3) // endPtsOfContours[0]
            appendUInt16BE(&g, 0) // instructionLength
            // 4 on-curve flags (bit 0 = 1)
            g.append(contentsOf: [0x01, 0x01, 0x01, 0x01])
            // xCoordinates (abs/rel): 60, +(width-120), 0, -(width-120)
            appendInt16BE(&g, 60)
            appendInt16BE(&g, width - 120)
            appendInt16BE(&g, 0)
            appendInt16BE(&g, -(width - 120))
            // yCoordinates: 0, 0, 700, 0 (note: flags don't have Y_IS_SAME, so give 4 signed int16)
            appendInt16BE(&g, 0)
            appendInt16BE(&g, 0)
            appendInt16BE(&g, 700)
            appendInt16BE(&g, 0)
            while g.count % 4 != 0 { g.append(0) }
            return g
        }

        // 1. glyf & loca (short format: offsets / 2)
        var glyf = Data()
        var locaOffsets: [UInt16] = [0]
        // Glyph 0 (.notdef): empty outline
        locaOffsets.append(UInt16(glyf.count / 2))
        for _ in sorted {
            let gb = rectGlyphBytes(width: 520)
            glyf.append(gb)
            locaOffsets.append(UInt16(glyf.count / 2))
        }
        var loca = Data()
        for off in locaOffsets { appendUInt16BE(&loca, off) }

        // 2. head
        var head = Data()
        appendUInt32BE(&head, 0x00010000) // version
        appendUInt32BE(&head, 0x00010000) // fontRevision
        appendUInt32BE(&head, 0) // checkSumAdjustment
        appendUInt32BE(&head, 0x5F0F3CF5) // magicNumber
        appendUInt16BE(&head, 0x000B) // flags
        appendUInt16BE(&head, 1000) // unitsPerEm
        head.append(Data(count: 16)) // created / modified
        appendInt16BE(&head, 0); appendInt16BE(&head, 0); appendInt16BE(&head, 600); appendInt16BE(&head, 750)
        appendUInt16BE(&head, 0) // macStyle
        appendUInt16BE(&head, 8) // lowestRecPPEM
        appendInt16BE(&head, 2) // fontDirectionHint
        appendInt16BE(&head, 0) // indexToLocFormat = 0 (short)
        appendInt16BE(&head, 0) // glyphDataFormat

        // 3. hhea
        var hhea = Data()
        appendUInt32BE(&hhea, 0x00010000)
        appendInt16BE(&hhea, 800) // ascender
        appendInt16BE(&hhea, -200) // descender
        appendInt16BE(&hhea, 0) // lineGap
        appendUInt16BE(&hhea, 600) // advanceWidthMax
        appendInt16BE(&hhea, 0); appendInt16BE(&hhea, 0); appendInt16BE(&hhea, 600)
        appendInt16BE(&hhea, 1); appendInt16BE(&hhea, 0); appendInt16BE(&hhea, 0)
        hhea.append(Data(count: 8))
        appendInt16BE(&hhea, 0) // metricDataFormat
        appendUInt16BE(&hhea, numGlyphs)

        // 4. maxp
        var maxp = Data()
        appendUInt32BE(&maxp, 0x00010000)
        appendUInt16BE(&maxp, numGlyphs)
        appendUInt16BE(&maxp, 4) // maxPoints
        appendUInt16BE(&maxp, 1) // maxContours
        maxp.append(Data(count: 20))

        // 5. hmtx
        var hmtx = Data()
        appendUInt16BE(&hmtx, 500); appendInt16BE(&hmtx, 0) // .notdef
        for _ in sorted {
            appendUInt16BE(&hmtx, 520); appendInt16BE(&hmtx, 60)
        }

        // 6. cmap (format 4, platform 3 encoding 1)
        var subtable = Data()
        let segCount = sorted.count + 1
        let segCountX2 = UInt16(segCount * 2)
        appendUInt16BE(&subtable, 4) // format
        let subLen = UInt16(16 + segCount * 8)
        appendUInt16BE(&subtable, subLen)
        appendUInt16BE(&subtable, 0) // language
        appendUInt16BE(&subtable, segCountX2)
        appendUInt16BE(&subtable, 2) // searchRange
        appendUInt16BE(&subtable, 0) // entrySelector
        appendUInt16BE(&subtable, segCountX2 &- 2) // rangeShift
        for cp in sorted { appendUInt16BE(&subtable, UInt16(cp)) }
        appendUInt16BE(&subtable, 0xFFFF) // endCode
        appendUInt16BE(&subtable, 0) // reservedPad
        for cp in sorted { appendUInt16BE(&subtable, UInt16(cp)) }
        appendUInt16BE(&subtable, 0xFFFF) // startCode
        for (idx, cp) in sorted.enumerated() {
            let gid = Int(idx + 1)
            let delta = Int16(truncatingIfNeeded: gid - Int(cp))
            appendInt16BE(&subtable, delta)
        }
        appendInt16BE(&subtable, 1) // 0xFFFF + 1 = 0 (.notdef)
        for _ in 0..<segCount { appendUInt16BE(&subtable, 0) } // idRangeOffset

        var cmap = Data()
        appendUInt16BE(&cmap, 0); appendUInt16BE(&cmap, 1)
        appendUInt16BE(&cmap, 3); appendUInt16BE(&cmap, 1); appendUInt32BE(&cmap, 12)
        cmap.append(subtable)

        // 7. name (minimal UTF-16BE PostScript & family record)
        let utf16Name = Data(familyName.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        var nameTbl = Data()
        appendUInt16BE(&nameTbl, 0); appendUInt16BE(&nameTbl, 2); appendUInt16BE(&nameTbl, 6 + 24)
        for nameID: UInt16 in [1, 6] {
            appendUInt16BE(&nameTbl, 3); appendUInt16BE(&nameTbl, 1); appendUInt16BE(&nameTbl, 0x0409)
            appendUInt16BE(&nameTbl, nameID); appendUInt16BE(&nameTbl, UInt16(utf16Name.count)); appendUInt16BE(&nameTbl, 0)
        }
        nameTbl.append(utf16Name)

        // 8. post
        var post = Data()
        appendUInt32BE(&post, 0x00030000)
        post.append(Data(count: 28))

        let tables: [(String, Data)] = [
            ("cmap", cmap), ("glyf", glyf), ("head", head), ("hhea", hhea),
            ("hmtx", hmtx), ("loca", loca), ("maxp", maxp), ("name", nameTbl), ("post", post)
        ]
        var sfnt = Data()
        appendUInt32BE(&sfnt, 0x00010000)
        appendUInt16BE(&sfnt, UInt16(tables.count))
        appendUInt16BE(&sfnt, 128); appendUInt16BE(&sfnt, 3); appendUInt16BE(&sfnt, 16)
        var tableOffset = 12 + tables.count * 16
        var paddedTables: [Data] = []
        for (tag, raw) in tables {
            var padded = raw
            while padded.count % 4 != 0 { padded.append(0) }
            sfnt.append(Data(tag.utf8.prefix(4)))
            appendUInt32BE(&sfnt, 0)
            appendUInt32BE(&sfnt, UInt32(tableOffset))
            appendUInt32BE(&sfnt, UInt32(raw.count))
            tableOffset += padded.count
            paddedTables.append(padded)
        }
        for t in paddedTables { sfnt.append(t) }
        return sfnt
    }

    // MARK: - 1. Embedded /FontFile2 Subset PDF

    static func embeddedFontSubsetPDFData(initialText: String = "Hello abc") -> Data {
        let scalars = Array(initialText.unicodeScalars)
        let fontProgram = minimalSubsetTrueTypeData(includedScalars: scalars, familyName: "Helvetica")
        let compressedFont = zlibDeflate(fontProgram)
        let widths = (32...126).map { code in
            scalars.contains(where: { $0.value == UInt32(code) }) ? "520" : "0"
        }.joined(separator: " ")

        let stream = "BT /F1 18 Tf 1 0 0 1 60 320 Tm (\(initialText)) Tj ET"
        var fontFileObj = Data("<< /Length \(compressedFont.count) /Length1 \(fontProgram.count) /Filter /FlateDecode >>\nstream\n".utf8)
        fontFileObj.append(compressedFont)
        fontFileObj.append(Data("\nendstream".utf8))

        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8),
            5: Data("<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+Helvetica /FirstChar 32 /LastChar 126 /Widths [\(widths)] /Encoding /WinAnsiEncoding /FontDescriptor 6 0 R >>".utf8),
            6: Data("<< /Type /FontDescriptor /FontName /ABCDEF+Helvetica /Flags 32 /FontBBox [0 -200 600 750] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile2 7 0 R >>".utf8),
            7: fontFileObj
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    // MARK: - 2. Full-Page Figure + Overlapping Inner Figure + Overlaid Text + Link (Phase 5 Repro)

    static func overlappingFullPageAndInnerFigurePDFData() -> Data {
        let bgPhoto = PDFFixture.photoLikeImage(width: 720, height: 405)
        let innerPhoto = PDFFixture.jpegBacked(PDFFixture.photoLikeImage(width: 240, height: 160))
        let page = PDFFixture.Page(
            text: [
                .init("Cardiac Output Formula", at: CGPoint(x: 60, y: 340), fontSize: 20),
                .init("Figure caption text on slide", at: CGPoint(x: 340, y: 120), fontSize: 16)
            ],
            images: [
                // Full-page background figure first, then inner figure on top
                .init(image: bgPhoto, rect: CGRect(x: 0, y: 0, width: 720, height: 405)),
                .init(image: innerPhoto, rect: CGRect(x: 330, y: 155, width: 220, height: 150))
            ]
        )
        let page2 = PDFFixture.Page(text: [.init("Second Page Destination", at: CGPoint(x: 60, y: 300), fontSize: 20)])
        return PDFFixture.makeData(pages: [page, page2])
    }

    // MARK: - 3. Rotated /Rotate 90 Slide + Inherited Form XObject

    static func rotatedSlideWithFormXObjectPDFData() -> Data {
        let photo = PDFFixture.photoLikeImage(width: 200, height: 120)
        // Build base page via Quartz first, or hand-write classic PDF with /Rotate 90 and Form XObject inheriting /Font
        let formStream = "BT /F1 16 Tf 1 0 0 1 80 220 Tm (Inherited Form Heading) Tj ET"
        // Page text drawn horizontally in page space, rotated via /Rotate 90 on page 3
        let page1Stream = """
        q 0 180 -120 0 260 120 cm /Im1 Do Q
        /Fm1 Do
        BT /F1 18 Tf 1 0 0 1 80 300 Tm (Rotated Slide Body) Tj ET
        """
        let page2Stream = "BT /F1 18 Tf 1 0 0 1 80 300 Tm (Page Two Target) Tj ET"

        var rgb = Data(count: 200 * 120 * 3)
        rgb.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<120 {
                for x in 0..<200 {
                    let i = (y * 200 + x) * 3
                    ptr[i] = UInt8(x * 255 / 199)
                    ptr[i + 1] = UInt8(y * 255 / 119)
                    ptr[i + 2] = ((x / 10 + y / 10) % 2 == 0) ? 220 : 40
                }
            }
        }
        _ = photo
        let compRGB = zlibDeflate(rgb)
        var imgObj = Data("<< /Type /XObject /Subtype /Image /Width 200 /Height 120 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length \(compRGB.count) >>\nstream\n".utf8)
        imgObj.append(compRGB)
        imgObj.append(Data("\nendstream".utf8))

        // Form XObject WITHOUT its own /Resources — inherits from invoking Page!
        let formObj = "<< /Type /XObject /Subtype /Form /BBox [0 0 500 400] /Length \(formStream.utf8.count) >>\nstream\n\(formStream)\nendstream"

        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R 8 0 R] /Count 2 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 405 720] /Rotate 90 /Resources << /Font << /F1 5 0 R >> /XObject << /Im1 6 0 R /Fm1 7 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(page1Stream.utf8.count) >>\nstream\n\(page1Stream)\nendstream".utf8),
            5: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            6: imgObj,
            7: Data(formObj.utf8),
            8: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 405 720] /Rotate 90 /Resources << /Font << /F1 5 0 R >> >> /Contents 9 0 R >>".utf8),
            9: Data("<< /Length \(page2Stream.utf8.count) >>\nstream\n\(page2Stream)\nendstream".utf8)
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }

    // MARK: - 4. Word Same-Row Table + Superscripts + Multi-Match Search Page

    static func stemAndTablePDFData() -> Data {
        let p1 = PDFFixture.Page(
            text: [
                .init("Calcium ion", at: CGPoint(x: 60, y: 330), fontSize: 16),
                .init("2+", at: CGPoint(x: 146, y: 337), fontSize: 10),
                .init("Dose", at: CGPoint(x: 60, y: 270), fontSize: 16),
                .init("500 mg", at: CGPoint(x: 320, y: 270), fontSize: 16),
                .init("Alpha target word and second target word here", at: CGPoint(x: 60, y: 200), fontSize: 16),
                .init("Another target occurrence on the same page", at: CGPoint(x: 60, y: 150), fontSize: 16)
            ]
        )
        let p2 = PDFFixture.Page(
            text: [
                .init("Page two unique summary line", at: CGPoint(x: 60, y: 300), fontSize: 16)
            ]
        )
        return PDFFixture.makeData(pages: [p1, p2])
    }

    // MARK: - 5. Hebrew RTL Document

    static func hebrewRTLPDFData() -> Data {
        let p1 = PDFFixture.Page(
            text: [
                .init("שלום עולם 123", at: CGPoint(x: 380, y: 300), fontSize: 18),
                .init("בדיקת חיפוש", at: CGPoint(x: 380, y: 240), fontSize: 18)
            ]
        )
        return PDFFixture.makeData(pages: [p1])
    }

    // MARK: - 6. Scanned Page with 3 Tr Invisible OCR + 16-bit Big-Endian Gray Image + Diagonal Polygon Clip

    static func scannedOCRAnd16BitAndDiagonalClipPDFData() -> Data {
        // 16-bit big-endian gradient raster (40x40)
        let w = 40, h = 40
        var raw16 = Data(count: w * h * 2)
        raw16.withUnsafeMutableBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<h {
                for x in 0..<w {
                    let val = UInt16((x + y) * 65535 / (w + h - 2))
                    let off = (y * w + x) * 2
                    ptr[off] = UInt8(val >> 8)       // MSB first (PDF 16-bit big-endian)
                    ptr[off + 1] = UInt8(val & 0xFF) // LSB
                }
            }
        }
        let comp16 = zlibDeflate(raw16)
        var img16Obj = Data("<< /Type /XObject /Subtype /Image /Width \(w) /Height \(h) /ColorSpace /DeviceGray /BitsPerComponent 16 /Filter /FlateDecode /Length \(comp16.count) >>\nstream\n".utf8)
        img16Obj.append(comp16)
        img16Obj.append(Data("\nendstream".utf8))

        // Diagonal-clipped photo next to text
        var rgb = Data(count: 120 * 90 * 3)
        rgb.withUnsafeMutableBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<90 {
                for x in 0..<120 {
                    let i = (y * 120 + x) * 3
                    ptr[i] = UInt8((x * 2) & 0xFF)
                    ptr[i + 1] = UInt8((y * 2) & 0xFF)
                    ptr[i + 2] = 180
                }
            }
        }
        let compDiag = zlibDeflate(rgb)
        var diagObj = Data("<< /Type /XObject /Subtype /Image /Width 120 /Height 90 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length \(compDiag.count) >>\nstream\n".utf8)
        diagObj.append(compDiag)
        diagObj.append(Data("\nendstream".utf8))

        // Full-bleed scan with 60+ chars of 3 Tr invisible OCR text + 16-bit image + diagonal clipped figure
        let stream = """
        q 180 0 0 180 60 120 cm /Im16 Do Q
        q 400 100 m 620 100 l 640 260 l 420 280 l 390 190 l h W n
          390 0 0 180 400 100 cm /ImDiag Do
        Q
        BT /F1 14 Tf 3 Tr
          1 0 0 1 70 250 Tm (Scanned invisible optical character recognition text layer over image) Tj
          1 0 0 1 70 220 Tm (Additional hidden OCR line inside full page scan region here) Tj
        ET
        BT /F1 14 Tf 0 Tr
          1 0 0 1 395 265 Tm (Adjacent visible slide label) Tj
        ET
        """
        let objects: [Int: Data] = [
            1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 5 0 R >> /XObject << /Im16 6 0 R /ImDiag 7 0 R >> >> /Contents 4 0 R >>".utf8),
            4: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8),
            5: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            6: img16Obj,
            7: diagObj
        ]
        return serializeClassicPDF(objects: objects, rootObjNum: 1)
    }
}
