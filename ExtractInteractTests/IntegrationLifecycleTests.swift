import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class IntegrationLifecycleTests: XCTestCase {
    func testRefusedSaveBlocksCloseQuitAndDocumentSwitch() throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        // A non-PDF destination invokes the actual refusal branch without opening
        // a modal panel or changing any file or folder permissions.
        let original=dir.appendingPathComponent("Unwritable.txt")
        let bytes=Data("Preserve this non-PDF".utf8)
        try bytes.write(to:original)
        let other=dir.appendingPathComponent("Next.pdf")
        try PDFFixture.makeData(pages:[.init()]).write(to:other)
        let viewer=NativePDFDocumentViewer(fileURL:original)
        let doc=PDFFixture.makeDocument(pages:[.init(text:[.init("Unsaved work",at:CGPoint(x:30,y:200))])])
        let view=CustomPDFView(frame:NSRect(x:0,y:0,width:600,height:400))
        let window=NSWindow(contentRect:view.bounds,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.contentView=view
        let state=viewer.docState
        state.primaryPDFView=view
        state.pdfDocument=doc
        state.hasUnsavedAnnotations=true
        state.hasPendingAnnotationEdits=true
        viewer.registerViewerSession()
        let manager=PDFDocumentWindowManager.shared
        defer { manager.unregisterSession(id:state.sessionID); window.close() }
        XCTAssertFalse(manager.windowShouldClose(window))
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp),.terminateCancel)
        XCTAssertNotNil(state.saveErrorMessage)
        XCTAssertTrue(state.hasUnsavedAnnotations)
        viewer.loadDocument(for:other)
        XCTAssertEqual(state.activeDocumentURL,original)
        XCTAssertTrue(state.pdfDocument === doc)
        XCTAssertTrue(state.hasUnsavedAnnotations)
        XCTAssertEqual(try Data(contentsOf:original),bytes)
        state.activeDocumentURL=dir.appendingPathComponent("Recovered.pdf")
        XCTAssertTrue(manager.windowShouldClose(window))
        XCTAssertFalse(state.hasUnsavedAnnotations)
        XCTAssertEqual(PDFDocument(url:state.activeDocumentURL)?.page(at:0)?.string,"Unsaved work")
    }

    func testPendingConflictPreventsTerminationWithoutWriting() throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("Decision.pdf")
        let initial=PDFFixture.makeData(pages:[.init()])
        try initial.write(to:url)
        let viewer=NativePDFDocumentViewer(fileURL:url)
        let state=viewer.docState
        state.pdfDocument=PDFFixture.makeDocument(pages:[.init(text:[.init("Pending decision",at:CGPoint(x:10,y:100))])])
        state.hasUnsavedAnnotations=true
        state.hasPendingAnnotationEdits=true
        state.saveLedger.conflictPending=true
        viewer.registerViewerSession()
        defer { PDFDocumentWindowManager.shared.unregisterSession(id:state.sessionID) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp),.terminateCancel)
        XCTAssertEqual(try Data(contentsOf:url),initial)
        XCTAssertTrue(state.hasUnsavedAnnotations)
    }

    func testEmbedOutlineKeepsUnflushedContentStreamText() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Outline.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to:url)
        let viewer = NativePDFDocumentViewer(fileURL:url)
        let state = viewer.docState
        let doc = try XCTUnwrap(PDFDocument(url:url))
        let store = PDFImageLayerStore.configureDocument(doc,sourceURL:url)
        state.pdfDocument = doc
        state.saveLedger.knownStamp = PDFDocumentSaver.DiskStamp(of:url)
        let page = try XCTUnwrap(doc.page(at:0))
        let selection = try XCTUnwrap(page.selectionForLine(at:CGPoint(x:120,y:206)))
        let rect = selection.bounds(for:page)
        let current = NSAttributedString(string:try XCTUnwrap(selection.string),attributes:[.font:NSFont.systemFont(ofSize:15)])
        let item = try XCTUnwrap(store.beginTextEdit(forOriginalRect:rect,attributedText:current,on:page,sampledBackgroundColor:.white))
        let run = PDFStyledTextRun(text:"Updated study note",x:rect.minX,baselineY:rect.minY+3,fontSize:15,isBold:false,isItalic:false,color:.black)
        let outcome = store.commitTextEdit(id:item.id,onPage:0,attributedText:NSAttributedString(string:"Updated study note"),runs:[run],newRect:rect,undoManager:nil)
        XCTAssertEqual(outcome,.committed)
        viewer.scheduleAutoSave(figureOnly:true)
        defer { state.autoSaveTask?.cancel() }
        XCTAssertTrue(state.hasUnsavedAnnotations)
        XCTAssertFalse(state.hasPendingAnnotationEdits)
        viewer.sidebar.outlineNodes = viewer.convertTOCItemsToNodes([PDFTOCItem(title:"Section 1",pageNumber:1)])
        viewer.embedViewerTOCToFile(overwrite:true)
        for _ in 0..<150 where state.hasUnsavedAnnotations || state.saveLedger.inFlight {
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertFalse(state.hasUnsavedAnnotations)
        let reopened = try XCTUnwrap(PDFDocument(url:url))
        XCTAssertEqual(PDFOutlineEngine.shared.extractTOC(from:reopened).items.map(\.title),["Section 1"])
        let text = try XCTUnwrap(reopened.page(at:0)?.string)
        print("QL_TOC clean=\(!state.hasUnsavedAnnotations) text=\(text.replacingOccurrences(of:"\n",with:" "))")
        XCTAssertTrue(text.contains("Updated study note"),text)
        XCTAssertFalse(text.contains("Alpha target"),text)
        XCTAssertEqual(reopened.pageCount,2)
        try Data(contentsOf:url).write(to:FileManager.default.temporaryDirectory.appendingPathComponent("ViewerOutline.pdf"))
    }

    func testCopyGuardsAndBookmarkState() throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Primary.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to:url)
        let viewer = NativePDFDocumentViewer(fileURL:url)
        let alias = dir.appendingPathComponent("Alias.pdf")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:url)
        let hard = dir.appendingPathComponent("Hard.pdf")
        try FileManager.default.linkItem(at:url,to:hard)
        for same in [url,alias,hard] { XCTAssertFalse(viewer.canExportCopy(to:same)) }
        XCTAssertTrue(viewer.canExportCopy(to:dir.appendingPathComponent("Different.pdf")))
        XCTAssertEqual(viewer.bookmarkActionLabel,"Bookmark this page")
        viewer.toggleBookmarkForCurrentPage()
        XCTAssertEqual(viewer.bookmarkActionLabel,"Remove bookmark")
        viewer.toggleBookmarkForCurrentPage()
        XCTAssertEqual(viewer.bookmarkActionLabel,"Bookmark this page")
        XCTAssertEqual(ViewerDocumentStateStore.load(for:url).bookmarkedPages,[])
    }
}
