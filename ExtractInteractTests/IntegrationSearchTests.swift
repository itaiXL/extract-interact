import XCTest
import PDFKit
@testable import ExtractInteract

@MainActor
final class IntegrationSearchTests:XCTestCase {
    func testRefreshMatchesFullRebuildAndDoesNotMutateOldIndex() {
        let old=PDFSearchIndex(rawTexts:["gone split\nword","Global word","ONLY global","café"])
        let updated=old.updating(pages:[0:"GLOBAL drift",1:"",2:"CAFÉ glu\ncose",7:"outside"])
        let expected=PDFSearchIndex(rawTexts:["GLOBAL drift","","CAFÉ glu\ncose","café"])
        XCTAssertEqual(updated.rawTexts,expected.rawTexts)
        XCTAssertEqual(updated.foldedTexts,expected.foldedTexts)
        XCTAssertEqual(updated.wordToPages,expected.wordToPages)
        XCTAssertEqual(updated.pageUTF16Lengths,expected.pageUTF16Lengths)
        XCTAssertEqual(updated.hasNewline,expected.hasNewline)
        XCTAssertEqual(Set(updated.uniqueWords),Set(expected.uniqueWords))
        XCTAssertEqual(Set(updated.splitEdgesByPage.keys),Set(expected.splitEdgesByPage.keys))
        XCTAssertEqual(old.wordToPages["global"],[1,2])
        XCTAssertEqual(old.rawTexts.first,"gone split\nword")
    }
    func testPostSavePageCountChangeDiscardsOldIndex() async throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("Insertion.pdf")
        let page=PDFFixture.Page(text:[.init("Unique origin",at:CGPoint(x:30,y:180))])
        try PDFFixture.makeData(pages:[page]).write(to:url)
        let bg=PDFBackgroundDocument(url:url,cacheFolder:nil,searchCacheFolder:nil)
        await bg.prewarmSearchIndex()
        let other=PDFFixture.Page(text:[.init("Inserted page",at:CGPoint(x:30,y:180))])
        try PDFFixture.makeData(pages:[other,page]).write(to:url,options:.atomic)
        await bg.didSaveDocument(editedPages:[0,1],updatedImageHotspots:[:])
        let matches=await bg.search(query:"origin",pageHotspots:[:],isFuzzy:false)
        XCTAssertEqual(matches.map(\.pageIndex),[1])
    }
    func testProtectedOwnerOnlyIndexIsMemoryOnly() async throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("Protected.pdf")
        let cache=dir.appendingPathComponent("Cache")
        let page=PDFFixture.Page(text:[.init("Synthetic marker",at:CGPoint(x:30,y:180))])
        try PDFFixture.protectedData(pages:[page],ownerPassword:"synthetic-owner",userPassword:nil).write(to:url)
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url:url)).isEncrypted)
        let built=await PDFSearchIndex.build(url:url,password:nil,cacheFolder:cache)
        let index=try XCTUnwrap(built)
        let identity=try XCTUnwrap(PDFSearchIndex.diskIdentity(for:url))
        index.saveToCache(url:url,expectedIdentity:identity,cacheFolder:cache)
        XCTAssertFalse(FileManager.default.fileExists(atPath:PDFSearchIndex.cacheFile(forIdentity:identity,in:cache).path))
    }

    func testMixedLiteralAndWrappedDiacriticPhraseKeepsUTF16Ranges() async {
        let raw = "🔬 Cafe noir and CAFÉ\nnoir, then cafe   noir."
        let index = PDFSearchIndex(rawTexts:[raw])
        let callbacks = PDFSearchEngine.IndexedPageCallbacks(normalizedRects:{ _,_ in [] },
            healedExact:{ _,_,_,_ in [] }, healedFuzzy:{ _,_,_,_,_,_ in [] })
        for query in ["cafe noir","cafe  noir"] {
            let matches = await PDFSearchEngine.shared.searchIndexed(query:query,index:index,callbacks:callbacks,pageHotspots:[:],isFuzzy:false)
            let expected = ["Cafe noir","CAFÉ\nnoir","cafe   noir"]
            XCTAssertEqual(matches.map(\.matchedText),expected)
            XCTAssertEqual(matches.compactMap(\.textRange),expected.map { (raw as NSString).range(of:$0) })
        }
    }
}
