import XCTest
@testable import ExtractInteract

final class IntegrationBoundsTests: XCTestCase {
    typealias Editor = PDFContentStreamEditor
    func testPredictorRejectsUnspecifiedBitDepthAndInvalidRows() throws {
        XCTAssertNil(Editor.undoPNGPredictor(Data([0,5]),columns:1,colors:1,bitsPerComponent:3))
        XCTAssertNil(Editor.undoPNGPredictor(Data([5,4]),columns:1,colors:1,bitsPerComponent:8))
        XCTAssertNil(Editor.undoTIFFPredictor2(Data([1,2]),columns:3,colors:1,bitsPerComponent:8))
        XCTAssertEqual(Editor.undoPNGPredictor(Data([1,2,3,4,2,1,1,1]),columns:3,colors:1,bitsPerComponent:8),Data([2,5,9,3,6,10]))
        XCTAssertEqual(Editor.undoTIFFPredictor2(Data([2,5,2,3]),columns:2,colors:2,bitsPerComponent:8),Data([2,5,4,8]))
    }
    func testTruncatedAndEmptyFlateFail() throws {
        XCTAssertNil(Editor.decompressFlate(Data()))
        let zipped=try XCTUnwrap(Editor.compressFlate(Data("Study".utf8)))
        XCTAssertNil(Editor.decompressFlate(Data(zipped.dropLast())))
        XCTAssertEqual(Editor.decompressFlate(zipped), Data("Study".utf8))
    }
    func testStreamKeywordInLiteralAndInvalidParameters() throws {
        let dict = "<< /Length 3 /Note (upstream) >>"
        XCTAssertEqual(Editor.decompressStreamObject(Data("\(dict)\nstream\nq Q\nendstream".utf8),dictStr:dict),Data("q Q".utf8))
        let compressed=try XCTUnwrap(Editor.compressFlate(Data([0,65])))
        for parameters in ["/Columns 0","/Colors -2","/BitsPerComponent 3","/Columns /Bad"] {
            let d="<< /Length \(compressed.count) /Filter /FlateDecode /DecodeParms << /Predictor 12 \(parameters) >> >>"
            let body=Data("\(d)\nstream\n".utf8)+compressed+Data("\nendstream".utf8)
            XCTAssertNil(Editor.decompressStreamObject(body,dictStr:d),parameters)
        }
    }
    func testBaselineInvalidationAlsoClearsEditableLineCache() {
        let owner=NSObject(), staging=NSObject()
        let h=Editor.documentCache(for:owner)
        h.setEditableLines([],for:0)
        Editor.clearBaselines(for:owner)
        XCTAssertNil(h.editableLines(for:0))
        h.setEditableLines([],for:0)
        _=Editor.documentCache(for:staging)
        Editor.replaceBaselines(for:owner,withFrom:staging)
        XCTAssertNil(h.editableLines(for:0))
    }
    func testStrayDelimiterAndBrokenXRefFieldsAreRejected() {
        XCTAssertTrue(Editor.parseTopLevelDictEntries(in:"<< ] >>").isEmpty)
        XCTAssertNil(Editor.parseIntArray(forKey:"W",in:"<< /W [1 bogus 2 3] >>"))
    }
    func testTinyLimitRejectsLongerStreamAndLargeDimensionsWithoutAllocation() throws {
        let body=Data(repeating:65,count:65537)
        let compressed=try XCTUnwrap(Editor.compressFlate(body))
        XCTAssertNil(Editor.decompressFlate(compressed,maximumOutput:65536))
        XCTAssertEqual(Editor.decompressFlate(compressed,maximumOutput:65537),body)
        XCTAssertNil(Editor.undoPNGPredictor(Data([0,1]),columns:.max,colors:2,bitsPerComponent:16))
        XCTAssertNil(Editor.undoTIFFPredictor2(Data([1]),columns:.max,colors:2,bitsPerComponent:8))
    }

    func testContentReferenceArrayNeverDropsOrAddsAStream() throws {
        var parser = Editor.PDFIncrementalFile(data:Data())
        parser.extraObjectBodies[1] = Data("<< /Length 1 >>\nstream\nq\nendstream".utf8)
        parser.extraObjectBodies[2] = Data("<< /Length 1 >>\nstream\nQ\nendstream".utf8)
        for (array, expected) in [("[1 0 R 2 0 R]",Data("q\nQ".utf8) as Data?),
                                  ("[1 0 R % unused 1 0 R\n 2 0 R]",Data("q\nQ".utf8)),
                                  ("[1 0 R 2 0]",nil),("[1 0 R /Bad]",nil),
                                  ("[(1 0 R)]",nil),("[1 0 R 2 0 R",nil)] {
            parser.extraObjectBodies[3] = Data(array.utf8)
            for contents in [array,"3 0 R"] {
                XCTAssertEqual(Editor.extractConcatenatedContents(forPageDict:"<< /Contents \(contents) >>",parser:&parser),expected,array)
            }
        }
    }

    func testIncrementalTrailersKeepCatalogAndInfoGenerations() throws {
        for usesStream in [false,true] {
            var pdf = Editor.PDFIncrementalFile(data:Data())
            pdf.rootObjNum = 1
            pdf.infoObjNum = 2
            pdf.entries[1] = .inUse(offset:9,gen:7)
            pdf.entries[2] = .inUse(offset:32,gen:3)
            pdf.usesXRefStream = usesStream
            let append = try XCTUnwrap(pdf.buildIncrementalAppend(objects:[(3,Data("<< >>".utf8))],newSize:4))
            XCTAssertNotNil(append.range(of:Data("/Root 1 7 R".utf8)))
            XCTAssertNotNil(append.range(of:Data("/Info 2 3 R".utf8)))
        }
    }
    func testPageTreeRejectsMalformedKidsAndCycles() throws {
        for kids in ["[3 0 R 4 0]","[2 0 R 3 0 R]","[2 0 R]"] {
            var pdf = Editor.PDFIncrementalFile(data:Data())
            pdf.rootObjNum=1
            pdf.extraObjectBodies[1]=Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)
            pdf.extraObjectBodies[2]=Data("<< /Type /Pages /Count 1 /Kids \(kids) >>".utf8)
            pdf.extraObjectBodies[3]=Data("<< /Type /Page /Parent 2 0 R >>".utf8)
            XCTAssertNil(pdf.pageObjectNumber(atIndex:0),kids)
            XCTAssertNil(pdf.pageObjectNumber(atIndex:0),kids)
        }
    }

    func testValidPageTreePrunesBranchesAndResolvesIndirectKids() {
        var pdf = Editor.PDFIncrementalFile(data:Data())
        pdf.rootObjNum = 1
        pdf.extraObjectBodies[1] = Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)
        pdf.extraObjectBodies[2] = Data("<< /Type /Pages /Count 3 /Kids 6 0 R >>".utf8)
        pdf.extraObjectBodies[6] = Data("[3 0 R % 12 0 R\n4 0 R]".utf8)
        pdf.extraObjectBodies[3] = Data("<< /Type /Pages /Count 2 /Kids [7 0 R 8 0 R] >>".utf8)
        for n in [4,7,8] { pdf.extraObjectBodies[n] = Data("<< /Type /Page >>".utf8) }
        XCTAssertEqual(pdf.pageObjectNumber(atIndex:2),4)
        XCTAssertEqual(pdf.pageObjectNumber(atIndex:0),7)
        XCTAssertEqual(pdf.pageObjectNumber(atIndex:1),8)
        XCTAssertNil(pdf.pageObjectNumber(atIndex:3))
    }
}
