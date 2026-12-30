import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class IntegrationPersistenceTests: XCTestCase {
    private func payload(_ label: String) -> Data {
        PDFFixture.makeData(pages: [.init(text:[.init(label,at:CGPoint(x:80,y:200))])])
    }

    func testReplacementWithPreservedModificationTimeAndLengthIsAConflict() throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Replacement.pdf")
        var old = payload("Earlier lab document")
        var incoming = payload("External revision")
        let size = max(old.count,incoming.count)
        old.append(Data(repeating:32,count:size-old.count))
        incoming.append(Data(repeating:32,count:size-incoming.count))
        let date = Date(timeIntervalSince1970:1700000000)
        try old.write(to:url)
        try FileManager.default.setAttributes([.modificationDate:date],ofItemAtPath:url.path)
        let stamp = try XCTUnwrap(PDFDocumentSaver.DiskStamp(of:url))
        try incoming.write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.modificationDate:date],ofItemAtPath:url.path)
        XCTAssertNotEqual(PDFDocumentSaver.DiskStamp(of:url),stamp)
        XCTAssertThrowsError(try PDFDocumentSaver.write(PDFDocument(data:old)!,to:url,onlyIfUnchangedSince:stamp)) { error in
            guard case PDFDocumentSaver.SaveError.changedOnDisk = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf:url),incoming)
    }

    func testCompetingCoordinatedWriterWinsWhileSaveWaits() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Coordinate.pdf")
        let old = payload("Initial")
        let other = payload("External coordinated writer has priority")
        try old.write(to:url)
        let doc = try XCTUnwrap(PDFDocument(data:payload("Local change")))
        let prepared = try PDFDocumentSaver.prepareWrite(doc,to:url,onlyIfUnchangedSince:PDFDocumentSaver.DiskStamp(of:url))
        let entered = DispatchSemaphore(value:0)
        let done = DispatchSemaphore(value:0)
        DispatchQueue.global(qos:.userInitiated).async {
            var err: NSError?
            NSFileCoordinator(filePresenter:nil).coordinate(writingItemAt:url,options:.forReplacing,error:&err) { u in
                entered.signal()
                Thread.sleep(forTimeInterval:0.35)
                do { try other.write(to:u,options:.atomic) } catch { XCTFail("writer: \(error)") }
            }
            XCTAssertNil(err)
            done.signal()
        }
        XCTAssertEqual(entered.wait(timeout:.now()+3),.success)
        let start = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await PDFDocumentSaver.completeWriteInBackground(prepared)
            XCTFail("Local save overwrote a coordinated write")
        } catch PDFDocumentSaver.SaveError.changedOnDisk { }
        print("QL_SAVE coordinated_wait_ms=\(Int((CFAbsoluteTimeGetCurrent()-start)*1000))")
        XCTAssertEqual(done.wait(timeout:.now()+3),.success)
        XCTAssertEqual(try Data(contentsOf:url),other)
    }

    func testSnapshotPreservesHiddenAndPrintFlagsAndFill() throws {
        let mark = PDFAnnotation(bounds:CGRect(x:30,y:60,width:110,height:80),forType:.square,withProperties:nil)
        mark.shouldPrint = false
        mark.shouldDisplay = false
        mark.interiorColor = .red
        let copy = try XCTUnwrap(PDFDocumentSaver.AnnotationSnapshot.capture(from:mark)).makePDFAnnotation()
        XCTAssertEqual(mark.shouldDisplay,copy.shouldDisplay)
        XCTAssertEqual(mark.shouldPrint,copy.shouldPrint)
        XCTAssertEqual(try XCTUnwrap(copy.interiorColor?.usingColorSpace(.sRGB)).redComponent,1,accuracy:0.01)
    }

    func testRepeatedBackgroundSavesAndReread() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Study.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to:url)
        let base=FileManager.default.temporaryDirectory
        let control=base.appendingPathComponent("PDFKitControl.pdf")
        try Data(contentsOf:url).write(to:control)
        for n in 0..<8 {
            let copy=try XCTUnwrap(PDFDocument(url:control))
            let page=try XCTUnwrap(copy.page(at:0))
            let mark=PDFAnnotation(bounds:CGRect(x:40,y:20,width:180,height:55),forType:.freeText,withProperties:nil)
            mark.font=NSFont(name:"Helvetica-Bold",size:16)
            mark.contents="Study "+String(n)
            for ann in page.annotations { page.removeAnnotation(ann) }
            page.addAnnotation(mark)
            let tmp=base.appendingPathComponent("PDFKitControl-"+String(n)+".pdf")
            XCTAssertTrue(copy.write(to:tmp))
            try Data(contentsOf:tmp).write(to:control,options:.atomic)
        }
        var times:[Int]=[], sizes:[Int]=[], rss = [currentResidentMiB()]
        for n in 0..<8 {
            let doc = try XCTUnwrap(PDFDocument(url:url))
            let page = try XCTUnwrap(doc.page(at:0))
            let box:PDFAnnotation
            if n==0 {
                box = NativeFreeTextAnnotation(bounds:CGRect(x:40,y:20,width:180,height:55),forType:.freeText,withProperties:nil)
                box.font = NSFont(name:"Helvetica-Bold",size:16)
                box.fontColor = .blue
                page.addAnnotation(box)
            } else {
                box = try XCTUnwrap(page.annotations.first { $0.type=="FreeText" })
            }
            box.contents = "Study \(n)"
            let t = CFAbsoluteTimeGetCurrent()
            let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(for:doc,sourceURL:url,password:nil,dirtyAnnotationPages:[0],dirtyRotationPages:[],outlineItems:nil))
            let prep = try PDFDocumentSaver.prepareWrite(doc,to:url,onlyIfUnchangedSince:PDFDocumentSaver.DiskStamp(of:url),keepingEarlierVersion:true,backgroundMutationPlan:plan)
            guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prep) else { return XCTFail("Superseded") }
            times.append(Int((CFAbsoluteTimeGetCurrent()-t)*1000))
            rss.append(currentResidentMiB())
            sizes.append(try Data(contentsOf:url).count)
            try Data(contentsOf:url).write(to:base.appendingPathComponent("LabSave-"+String(n)+".pdf"))
            let reopened = try XCTUnwrap(PDFDocument(url:url))
            XCTAssertEqual(reopened.page(at:0)?.annotations.filter { $0.type=="FreeText" }.map(\.contents),["Study \(n)"])
            XCTAssertTrue(reopened.page(at:0)?.string?.contains("Alpha target") == true)
            XCTAssertEqual(reopened.pageCount,2)
        }
        let first = try XCTUnwrap(PDFDocumentSaver.sessionOriginalBackup(of:url))
        XCTAssertEqual(PDFDocument(url:first.url)?.page(at:0)?.annotations.count,0)
        XCTAssertEqual(PDFDocumentSaver.appBackups(of:url).count,3)
        print("QL_SAVE repeated_ms=\(times) bytes=\(sizes) rss=\(rss)")
        try Data(contentsOf:url).write(to:FileManager.default.temporaryDirectory.appendingPathComponent("AfterEight.pdf"))
    }
}
