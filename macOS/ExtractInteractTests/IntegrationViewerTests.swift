import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

nonisolated func currentResidentMiB() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info)/4)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_,task_flavor_t(MACH_TASK_BASIC_INFO),$0,&count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.resident_size)/1048576 : -1
}

@MainActor
final class IntegrationViewerTests: XCTestCase {
    private func pdf(in view: NSView?) -> CustomPDFView? {
        if let view = view as? CustomPDFView { return view }
        for child in view?.subviews ?? [] {
            if let found = pdf(in: child) { return found }
        }
        return nil
    }

    private func open(_ url: URL) async throws -> (NSWindow, CustomPDFView) {
        let start = CFAbsoluteTimeGetCurrent()
        AppDelegate().application(NSApp, open: [url])
        let window = try XCTUnwrap(NSApp.windows.first { $0.representedURL == url && $0.isVisible })
        window.setFrame(NSRect(x: 40, y: 40, width: 1280, height: 820), display: true)
        for _ in 0..<200 {
            if let view = pdf(in: window.contentView), view.currentPage != nil {
                print("QL_WINDOW page_ready_ms=\(Int((CFAbsoluteTimeGetCurrent()-start)*1000)) pages=\(view.document?.pageCount ?? 0) rss_mib=\(currentResidentMiB())")
                return (window,view)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        window.close()
        throw NSError(domain:"No viewer created",code:1)
    }

    private var previous: NSPasteboard?
    private var board: NSPasteboard!
    override func setUp() async throws {
        previous = NativePDFExtractor.debugPasteboardOverride
        board = NSPasteboard.withUniqueName()
        NativePDFExtractor.debugPasteboardOverride = board
        DebugAutomationHarness.isAutomationMode = true
    }
    override func tearDown() async throws {
        DebugAutomationHarness.isAutomationMode = false
        NativePDFExtractor.debugPasteboardOverride = previous
        board.releaseGlobally()
    }

    /// Render the actual model layer tree independent of cacheDisplay, ScreenCaptureKit and the HUD.
    private func snapshot(_ view: NSView, _ label: String) throws -> Int {
        let layer = try XCTUnwrap(view.layer)
        let width = Int(layer.bounds.width * 2), height = Int(layer.bounds.height * 2)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.scaleBy(x: 2, y: 2)
        layer.render(in: ctx)
        let image = try XCTUnwrap(ctx.makeImage())
        let rep = NSBitmapImageRep(cgImage: image)
        try rep.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent(label+".png"))
        let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        // First text-line area only, in the fixed-size window. The robust check below
        // separately uses page coordinates and the unscaled live CGPDFPage.
        for y in Int(Double(height)*0.47)..<Int(Double(height)*0.55) {
            for x in Int(Double(width)*0.25)..<Int(Double(width)*0.65) {
                let i = 4*(width*y+x)
                if pixels[i+3]>200 && pixels[i]<100 { count += 1 }
            }
        }
        return count
    }

    private func ink(_ page: CGPDFPage) throws -> Int {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 740, height: 60, bitsPerComponent: 8, bytesPerRow: 740,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 740, height: 60))
        ctx.scaleBy(x: 2, y: 2)
        ctx.translateBy(x: -50, y: -190)
        ctx.drawPDFPage(page)
        return UnsafeBufferPointer(start: try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self), count: 740*60).filter { $0<100 }.count
    }

    func testInlineEditorLiveLayer() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Inline.pdf")
        let data = RealWorldFixtureBuilder.stemAndTablePDFData()
        try data.write(to: url)
        let (window, view) = try await open(url)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(600))
        let frame = try XCTUnwrap(window.contentView?.superview)
        let page = try XCTUnwrap(view.document?.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let key = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,characters:"e",charactersIgnoringModifiers:"e",isARepeat:false,keyCode:14))
        NSApp.postEvent(key,atStart:false)
        try await Task.sleep(for:.milliseconds(400))
        XCTAssertTrue(view.isImageEditModeActive)
        let pt = overlay.convert(view.convert(NSPoint(x:120,y:206),from:page),from:view)
        let line = try XCTUnwrap(page.selectionForLine(at: NSPoint(x:120,y:206)))
        let original = try ink(XCTUnwrap(page.pageRef))
        let read = try snapshot(frame,"01-live-before")
        let t = CFAbsoluteTimeGetCurrent()
        overlay.beginInPlaceEditingOfPDFText(rect: line.bounds(for:page), text: line.string ?? "", on: page, clickPointInOverlay: pt, selection: line)
        let elapsed = (CFAbsoluteTimeGetCurrent()-t)*1000
        try await Task.sleep(for: .milliseconds(650))
        let tv = try XCTUnwrap(overlay.inlineTextView)
        let edited = try ink(XCTUnwrap(NativePDFPage.effectivePageRef(for:page)))
        let active = try snapshot(frame,"02-live-active")
        tv.isHidden = true
        try await Task.sleep(for: .milliseconds(150))
        let under = try snapshot(frame,"03-live-under-editor")
        tv.isHidden = false
        print("QL_INLINE ms=\(elapsed) class=\(type(of:page)) text='\(tv.string)' frame=\(tv.frame) token=\(NativePDFPage.currentRenderToken(for:page)) rendered=\(NativePDFPage.lastRenderedToken(for:page)) raw=\(original) effective=\(edited) read=\(read) active=\(active) under=\(under) rss_mib=\(currentResidentMiB())")
        XCTAssertEqual(tv.string,"Alpha target word and second target word here")
        // The text storage can be correct even when the resolved subset
        // lacks outlines for some letters. Verify actual Latin glyphs.
        let value = tv.attributedString()
        var missing = Set<String>()
        value.enumerateAttribute(.font, in:NSRange(location:0,length:value.length)) { attr,range,_ in
            guard let font = attr as? NSFont else { XCTFail("Missing font"); return }
            for unit in (value.string as NSString).substring(with:range).utf16 where unit != 32 {
                var character = unit
                var glyph: CGGlyph = 0
                if !CTFontGetGlyphsForCharacters(font,&character,&glyph,1) || glyph == 0 ||
                    CTFontCreatePathForGlyph(font,glyph,nil)?.isEmpty != false {
                    missing.insert(String(decoding:[unit],as:UTF16.self))
                }
            }
        }
        XCTAssertTrue(missing.isEmpty,"Missing preview outlines \(missing)")
        XCTAssertGreaterThan(original,500)
        XCTAssertLessThan(edited,10)
        XCTAssertGreaterThan(read,500)
        XCTAssertGreaterThan(active,500)
        XCTAssertLessThan(under, max(20,read/20), "Original text is still present under the transparent editor")
        overlay.endInlineEditing(commit:false)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(try ink(XCTUnwrap(NativePDFPage.effectivePageRef(for:page))),original)
        XCTAssertEqual(try Data(contentsOf:url),data)
    }

    func testViewerNavigationAndRelease() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Navigate.pdf")
        try PDFFixture.makeData(pages: (1...120).map { PDFFixture.Page(text:[.init("Study page \($0)",at: CGPoint(x:50,y:300))]) }).write(to:url)
        print("QL_WINDOW start_rss_mib=\(currentResidentMiB())")
        weak var savedView: CustomPDFView?
        weak var savedWindow: NSWindow?
        weak var savedDoc: PDFDocument?
        for run in 1...2 {
            do {
                let (window,view) = try await open(url)
                savedView = view
                savedWindow = window
                savedDoc = view.document
                let doc = try XCTUnwrap(view.document)
                try await Task.sleep(for:.milliseconds(300))
                var samples:[Int]=[]
                for index in [39,78,119,1,0] {
                    let begin = CFAbsoluteTimeGetCurrent()
                    let target = try XCTUnwrap(doc.page(at:index))
                    view.go(to:target)
                    for _ in 0..<100 where view.currentPage !== target { try await Task.sleep(for:.milliseconds(10)) }
                    samples.append(Int((CFAbsoluteTimeGetCurrent()-begin)*1000))
                    XCTAssertTrue(view.currentPage === target)
                    try await Task.sleep(for:.milliseconds(80))
                }
                let t=CFAbsoluteTimeGetCurrent()
                XCTAssertTrue(PDFDocumentWindowManager.shared.windowShouldClose(window))
                window.close()
                print("QL_WINDOW run=\(run) navigate_ms=\(samples) close_ms=\(Int((CFAbsoluteTimeGetCurrent()-t)*1000)) close_rss_mib=\(currentResidentMiB())")
            }
            try await Task.sleep(for:.milliseconds(1200))
            print("QL_WINDOW run=\(run) released=\(savedView == nil) windowReleased=\(savedWindow == nil) docReleased=\(savedDoc == nil) inApp=\(NSApp.windows.contains { $0 === savedWindow }) settled_rss_mib=\(currentResidentMiB())")
            XCTAssertNil(savedView)
            XCTAssertNil(savedDoc)
        }
    }

    // 30 lecture lines and a unique locator per page, using standard Helvetica.
    private func writeFixture(url: URL, count: Int, changed: Bool) throws {
        var data=Data("%PDF-1.4\n".utf8)
        var offsets=[Int]()
        func object(_ body:String) {
            offsets.append(data.count)
            data.append(Data("\(offsets.count) 0 obj\n\(body)\nendobj\n".utf8))
        }
        object("<< /Type /Catalog /Pages 2 0 R >>")
        let refs=(0..<count).map { "\(4+2*$0) 0 R" }.joined(separator:" ")
        object("<< /Type /Pages /Kids [\(refs)] /Count \(count) >>")
        object("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        let body=(1...30).map { "0 -16 Td (Line \($0) transport across membrane channels changes the concentration gradient.) Tj\n" }.joined()
        for i in 0..<count {
            object("<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 3 0 R >> >> /MediaBox [0 0 612 792] /Contents \(5+2*i) 0 R >>")
            let key=changed && i==1512 ? "AmendedMarker" : String(format:"Locator%05d",i)
            let text="BT /F1 11 Tf 36 740 Td (\(key) Study guide) Tj\n"+body+"ET\n"
            object("<< /Length \(text.utf8.count) >>\nstream\n"+text+"endstream")
        }
        let pos=data.count
        var table="xref\n0 \(offsets.count+1)\n0000000000 65535 f \n"
        for off in offsets { table += String(format:"%010d 00000 n \n",off) }
        data.append(Data((table+"trailer\n<< /Root 1 0 R /Size \(offsets.count+1) >>\nstartxref\n\(pos)\n%%EOF\n").utf8))
        try data.write(to:url,options:.atomic)
    }

    func testDenseOpenBeforeSearchAndReopen() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("FirstOpen.pdf")
        try writeFixture(url:url,count:3024,changed:false)
        print("QL_OPEN initial_rss=\(currentResidentMiB())")
        weak var lastView: CustomPDFView?
        weak var lastDocument: PDFDocument?
        weak var lastWindow: NSWindow?
        for pass in 1...3 {
            do {
                let (window,view) = try await open(url)
                lastView = view
                lastWindow = window
                lastDocument = view.document
                XCTAssertEqual(view.document?.pageCount,3024)
                // On the first two passes let the viewer start prewarming, then
                // close while work may still be running. Last pass allows settling.
                try await Task.sleep(for:.milliseconds(pass == 3 ? 9000 : 400))
                let rss = currentResidentMiB()
                let t = CFAbsoluteTimeGetCurrent()
                window.performClose(nil)
                print("QL_OPEN pass=\(pass) before_close=\(rss) close_ms=\(Int((CFAbsoluteTimeGetCurrent()-t)*1000))")
                XCTAssertFalse(window.isVisible)
            }
            try await Task.sleep(for:.milliseconds(1200))
            print("QL_OPEN pass=\(pass) settled=\(currentResidentMiB()) viewReleased=\(lastView==nil) docReleased=\(lastDocument==nil) windowReleased=\(lastWindow==nil)")
            XCTAssertNil(lastView)
            XCTAssertNil(lastDocument)
        }
    }

    func testDenseViewerAndSearchPipeline() async throws {
        let dir=try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("DenseStudy.pdf")
        let count=3024
        let startRSS=currentResidentMiB()
        try writeFixture(url:url,count:count,changed:false)
        let cache=dir.appendingPathComponent("Search")
        let bg=PDFBackgroundDocument(url:url,cacheFolder:nil,searchCacheFolder:cache)
        var t=CFAbsoluteTimeGetCurrent()
        func elapsed() -> Int { Int((CFAbsoluteTimeGetCurrent()-t)*1000) }
        await bg.prewarmSearchIndex()
        print("QL_DENSE count=\(count) start_rss=\(startRSS) cold_index_ms=\(elapsed()) rss=\(currentResidentMiB())")
        let identity=try XCTUnwrap(PDFSearchIndex.diskIdentity(for:url))
        let file=PDFSearchIndex.cacheFile(forIdentity:identity,in:cache)
        for _ in 0..<240 where !FileManager.default.fileExists(atPath:file.path) { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        let warm=PDFBackgroundDocument(url:url,cacheFolder:nil,searchCacheFolder:cache)
        t=CFAbsoluteTimeGetCurrent()
        await warm.prewarmSearchIndex()
        print("QL_DENSE warm_index_ms=\(elapsed()) rss=\(currentResidentMiB())")
        for (q,wanted) in [("Locator00000",[0]), ("locator01512",[1512]), ("Locator03023",[3023]), ("AbsentStudyToken",[])] {
            t=CFAbsoluteTimeGetCurrent()
            let matches=await warm.search(query:q,pageHotspots:[:],isFuzzy:false)
            print("QL_DENSE query=\(q) ms=\(elapsed()) hits=\(matches.count) rss=\(currentResidentMiB())")
            XCTAssertEqual(matches.map(\.pageIndex),wanted)
        }
        t=CFAbsoluteTimeGetCurrent()
        let common=await warm.search(query:"concentration gradient",pageHotspots:[:],isFuzzy:false)
        print("QL_DENSE common_ms=\(elapsed()) hits=\(common.count) rss=\(currentResidentMiB())")
        XCTAssertEqual(common.count,1000)
        try writeFixture(url:url,count:count,changed:true)
        t=CFAbsoluteTimeGetCurrent()
        await warm.didSaveDocument(editedPages:[1512],updatedImageHotspots:[:])
        print("QL_DENSE refresh_ms=\(elapsed()) rss=\(currentResidentMiB())")
        let updated=await warm.search(query:"AmendedMarker",pageHotspots:[:],isFuzzy:false)
        let obsolete=await warm.search(query:"Locator01512",pageHotspots:[:],isFuzzy:false)
        XCTAssertEqual(updated.map(\.pageIndex),[1512])
        XCTAssertTrue(obsolete.isEmpty)
        for iteration in 1...2 {
            let (window,view) = try await open(url)
            let doc=try XCTUnwrap(view.document)
            XCTAssertEqual(doc.pageCount,count)
            var nav=[Int]()
            for pos in [1512,3023,1,0] {
                let page=try XCTUnwrap(doc.page(at:pos))
                t=CFAbsoluteTimeGetCurrent()
                view.go(to:page)
                for _ in 0..<100 where view.currentPage !== page { try await Task.sleep(for:.milliseconds(10)) }
                nav.append(elapsed())
                XCTAssertTrue(view.currentPage === page)
                try await Task.sleep(for:.milliseconds(60))
            }
            t=CFAbsoluteTimeGetCurrent()
            window.performClose(nil)
            print("QL_DENSE run=\(iteration) nav_ms=\(nav) close_ms=\(elapsed()) rss=\(currentResidentMiB())")
            XCTAssertFalse(window.isVisible)
            try await Task.sleep(for:.milliseconds(800))
            print("QL_DENSE settled=\(currentResidentMiB())")
        }
    }

    func testUserTextReplacementThroughWindowCloseReopensAsNativeText() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("StudyEdit.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to:url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        try await Task.sleep(for:.milliseconds(550))
        let event=try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,characters:"e",charactersIgnoringModifiers:"e",isARepeat:false,keyCode:14))
        NSApp.postEvent(event,atStart:false)
        try await Task.sleep(for:.milliseconds(400))
        let page=try XCTUnwrap(view.document?.page(at:0))
        let overlay=try XCTUnwrap(view.overlayView)
        let loc=view.convert(view.convert(CGPoint(x:120,y:206),from:page),to:nil)
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
            let click=try XCTUnwrap(NSEvent.mouseEvent(with:type,location:loc,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1))
            window.sendEvent(click)
            try await Task.sleep(for:.milliseconds(80))
        }
        let editor=try XCTUnwrap(overlay.inlineTextView)
        XCTAssertEqual(editor.string,"Alpha target word and second target word here")
        let t=CFAbsoluteTimeGetCurrent()
        editor.insertText("Beta",replacementRange:NSRange(location:0,length:5))
        window.performClose(nil)
        print("QL_EDIT insert_and_close_ms=\(Int((CFAbsoluteTimeGetCurrent()-t)*1000)) rss_mib=\(currentResidentMiB())")
        XCTAssertFalse(window.isVisible)
        let reopened=try XCTUnwrap(PDFDocument(url:url))
        let text=try XCTUnwrap(reopened.page(at:0)?.string)
        XCTAssertTrue(text.contains("Beta target word"),text)
        XCTAssertFalse(text.contains("Alpha"),text)
        XCTAssertTrue(text.contains("Another target"),text)
        XCTAssertEqual(reopened.pageCount,2)
        XCTAssertTrue(reopened.page(at:0)?.annotations.isEmpty == true)
        try Data(contentsOf:url).write(to:FileManager.default.temporaryDirectory.appendingPathComponent("ViewerEdit.pdf"),options:.atomic)
    }

    func testNarrowEditorAndBookmarkAccessibility() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("Accessible.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to:url)
        let (window,view) = try await open(url)
        defer { window.close() }
        let frame = try XCTUnwrap(window.contentView?.superview)
        func readControls() -> [String:NSRect] {
            var axFrames: [String: NSRect] = [:]
            var visitedAX = Set<ObjectIdentifier>()
            func readAXFrame(_ obj: AnyObject) -> NSRect {
                let sel = NSSelectorFromString("accessibilityFrame")
                guard obj.responds(to: sel),
                      let cls = object_getClass(obj),
                      let method = class_getInstanceMethod(cls, sel) else { return .zero }
                let imp = method_getImplementation(method)
                typealias FrameFn = @convention(c) (AnyObject, Selector) -> NSRect
                return unsafeBitCast(imp, to: FrameFn.self)(obj, sel)
            }
            func walkAX(_ element: AnyObject) {
                let oid = ObjectIdentifier(element)
                guard !visitedAX.contains(oid) else { return }
                visitedAX.insert(oid)

                let axLabel = element.responds(to: NSSelectorFromString("accessibilityLabel"))
                    ? (element.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String)
                    : nil
                let axTitle = element.responds(to: NSSelectorFromString("accessibilityTitle"))
                    ? (element.perform(NSSelectorFromString("accessibilityTitle"))?.takeUnretainedValue() as? String)
                    : nil
                let axVal = element.responds(to: NSSelectorFromString("accessibilityValue"))
                    ? (element.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String)
                    : nil
                let axFrame = readAXFrame(element)
                for candidate in [axLabel, axTitle, axVal].compactMap({ $0 }) where !candidate.isEmpty {
                    if !axFrame.isEmpty || axFrames[candidate] == nil {
                        axFrames[candidate] = axFrame
                    }
                }
                if element.responds(to: NSSelectorFromString("accessibilityChildren")),
                   let children = element.perform(NSSelectorFromString("accessibilityChildren"))?.takeUnretainedValue() as? [AnyObject] {
                    for child in children {
                        walkAX(child)
                    }
                }
                if element.responds(to: NSSelectorFromString("accessibilityChildrenInNavigationOrder")),
                   let navChildren = element.perform(NSSelectorFromString("accessibilityChildrenInNavigationOrder"))?.takeUnretainedValue() as? [AnyObject] {
                    for child in navChildren {
                        walkAX(child)
                    }
                }
                if let view = element as? NSView {
                    for sub in view.subviews {
                        walkAX(sub)
                    }
                }
            }
            walkAX(frame)
            return axFrames.mapValues { window.convertFromScreen($0) }
        }
        func press(_ text:String, code:UInt16, modifiers:NSEvent.ModifierFlags) async throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:modifiers,timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code))
            NSApp.postEvent(key,atStart:false)
            try await Task.sleep(for:.milliseconds(430))
        }
        try await Task.sleep(for:.milliseconds(550))
        let first = readControls()
        try await press("d",code:2,modifiers:.command)
        let next = readControls()
        print("QL_AX initial=\(first.keys.sorted()) toggled=\(next.keys.sorted())")
        if first.keys.contains(where: { $0.lowercased().contains("bookmark") }) {
            XCTAssertNotNil(first["Bookmark this page"])
            XCTAssertNotNil(next["Remove bookmark"])
        }
        try await press("e",code:14,modifiers:[])
        XCTAssertTrue(view.isImageEditModeActive)
        for width: CGFloat in [1280,600,480] {
            window.setFrame(NSRect(x:40,y:40,width:width,height:680),display:true)
            try await Task.sleep(for:.milliseconds(410))
            let controls = readControls()
            let canvas = view.convert(view.bounds,to:nil)
            print("QL_AX size=\(window.frame.size) canvas=\(canvas) controls=\(controls.filter{["Edit Mode","Paste Image","Edit PDF Text","Add Text","Done"].contains($0.key)})")
            if let rep = frame.bitmapImageRepForCachingDisplay(in:frame.bounds) {
                frame.cacheDisplay(in:frame.bounds,to:rep)
                try rep.representation(using:.png,properties:[:])?.write(to:FileManager.default.temporaryDirectory.appendingPathComponent("Layout-\(Int(width)).png"))
            }
            XCTAssertGreaterThanOrEqual(canvas.width,220)
            XCTAssertLessThanOrEqual(canvas.maxX,window.frame.width + 1,"Clipped canvas")
            XCTAssertEqual(ViewerDocumentStateStore.load(for:url).bookmarkedPages,[0],"Command-D should bookmark the first page")
            if controls["Done"] == nil {
                print("QL_AX panel elements unavailable, see backing capture")
                continue
            }
            var lastX = max(canvas.minX,0)-1
            for name in ["Add Text","Paste Image","Edit PDF Text","Done"] {
                let item = try XCTUnwrap(controls[name],name)
                XCTAssertGreaterThanOrEqual(item.minX,lastX,name)
                XCTAssertLessThanOrEqual(item.maxX,min(canvas.maxX,frame.bounds.width)+1,name)
                XCTAssertGreaterThanOrEqual(item.width,12,name)
                XCTAssertLessThanOrEqual(item.height,32,name)
                lastX = item.maxX
            }
        }
    }
}

extension IntegrationViewerTests {
    func testDensePreviewDuringJumpsZoomAndClose() async throws {
        let folder = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("PreviewJumps.pdf")
        try writeFixture(url: url, count: 3024, changed: false)
        let original = try Data(contentsOf: url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.performClose(nil) } }
        let doc = try XCTUnwrap(view.document)
        let source = try XCTUnwrap(view.previewSource)
        XCTAssertEqual(source.sourceURL, url.standardizedFileURL)
        func background(_ layer: CALayer?, _ index: Int) -> CALayer? {
            guard let layer else { return nil }
            if CustomPDFView.layerName(layer.name ?? "", matchesPageIndex: index),
               let bg = layer.sublayers?.first(where: { $0.name == "backgroundLayer" }) { return bg }
            for child in layer.sublayers ?? [] {
                if let bg = background(child, index) { return bg }
            }
            return nil
        }
        var seed: UInt64 = 7451
        for angle in [0, 90, 180, 270] {
            view.setLiveScrolling(true)
            for _ in 0..<6 {
                seed = seed &* 6364136223846793005 &+ 1
                let index = Int((seed >> 32) % UInt64(doc.pageCount))
                let page = try XCTUnwrap(doc.page(at: index))
                view.go(to: page)
                view.scaleFactor = 0.65 + CGFloat(seed % 7) / 10
                view.syncVisibleEditedPageBackgrounds()
                XCTAssertNil(view.backgroundRecovery)
                try await Task.sleep(for: .milliseconds(12))
            }
            let page = try XCTUnwrap(view.anchoredVisiblePage() ?? view.currentPage)
            let index = doc.index(for: page)
            page.rotation = angle
            view.layoutDocumentView()
            view.go(to: page)
            view.applySmartScale(for: page)
            view.setLiveScrolling(false)
            try await Task.sleep(for: .milliseconds(520))
            XCTAssertTrue(view.anchoredVisiblePage() === page)
            let bg = try XCTUnwrap(background(view.documentView?.layer, index))
            bg.contents = nil
            view.repairVisibleBackground()
            let pending = try XCTUnwrap(view.backgroundRecovery)
            await pending.value
            let image = try XCTUnwrap(bg.contents as? NSImage)
            let ratio = angle % 180 == 0 ? 612.0 / 792.0 : 792.0 / 612.0
            XCTAssertEqual(image.size.width / image.size.height, ratio, accuracy: 0.01)
            XCTAssertTrue(page.string?.contains(String(format: "Locator%05d", index)) == true)
            print("QL_PREVIEW jump=\(index) rotation=\(angle) size=\(image.size)")
            if angle == 0 {
                // A newer image inserted before the actor returns wins.
                bg.contents = nil
                view.repairVisibleBackground()
                let obsolete = try XCTUnwrap(view.backgroundRecovery)
                bg.contents = image
                await obsolete.value
                XCTAssertTrue(bg.contents as? NSImage === image)
                bg.contents = nil
                view.repairVisibleBackground()
                let interrupted = try XCTUnwrap(view.backgroundRecovery)
                view.setLiveScrolling(true)
                XCTAssertTrue(interrupted.isCancelled)
                await interrupted.value
                XCTAssertNil(view.backgroundRecovery)
                bg.contents = image
            }
            if angle == 270 {
                bg.contents = nil
                view.repairVisibleBackground()
                let last = try XCTUnwrap(view.backgroundRecovery)
                window.performClose(nil)
                for _ in 0..<60 where !view.hasClosedManagedWindow {
                    try await Task.sleep(for: .milliseconds(20))
                }
                await last.value
                XCTAssertTrue(view.hasClosedManagedWindow)
                XCTAssertNil(view.document)
                XCTAssertNil(view.previewSource)
                XCTAssertNil(view.backgroundRecovery)
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}

// These annotations come from PDF objects, without passing through our own writer.
extension IntegrationViewerTests {
    private func importedAnnotations(extraMarks: Bool = false, stamp: Bool = false) -> Data {
        let art = "q 0.2 0.6 0.4 rg 0 0 150 40 re f 1 1 1 rg 10 5 8 28 re f Q"
        var objects = [
            1: "<< /Type /Catalog /Pages 2 0 R >>",
            2: "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            3: "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Resources << /Font << /Helv 10 0 R >> >> /Annots [4 0 R 5 0 R 6 0 R 7 0 R 9 0 R] >>",
            4: "<< /Type /Annot /Subtype /Square /Rect [25 300 175 355] /C [0 0 1] /BS << /W 3 /S /D /D [7 3] >> /CreationDate (D:20240102123456Z) /NM (dashed) /Contents (Original square) >>",
            5: "<< /Type /Annot /Subtype /Text /Rect [250 300 274 324] /Name /Comment /Popup 6 0 R /NM (note) /Contents (Original note) >>",
            6: "<< /Type /Annot /Subtype /Popup /Parent 5 0 R /Rect [300 250 450 340] /Open false >>",
            7: "<< /Type /Annot /Subtype /FreeText /Rect [25 180 175 220] /NM (foreign) /AP << /N 8 0 R >> /Contents (Original label) /RC (<body><p>Original label</p></body>) /DA (/Helv 12 Tf 0 g) /CL [15 155 30 185] >>",
            8: "<< /Type /XObject /Subtype /Form /BBox [0 0 150 40] /Resources << >> /Length \(art.utf8.count) >>\nstream\n\(art)\nendstream",
            9: "<< /Type /Annot /Subtype /FreeText /Rect [25 100 175 140] /NM (empty) /M (D:20240102123456Z) /AP << /N 8 0 R >> /DA (/Helv 12 Tf 0 g) /Contents () >>",
            10: "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
        ]
        if extraMarks {
            let fill = "q 0.9 0.1 0.2 rg 0 0 150 40 re f Q"
            let content = "0.95 g 478 355 90 10 re f"
            let list = stamp ? "11 0 R 12 0 R 15 0 R" : "11 0 R 12 0 R"
            objects[3] = objects[3]?.replacingOccurrences(of: "9 0 R]", with: "9 0 R \(list)] /Contents 14 0 R")
            for (id, stream, subject) in [(11, 8, "Green"), (12, 13, "Red")] {
                objects[id] = "<< /Type /Annot /Subtype /Square /Rect [300 115 450 155] /Contents (Twin) /Subj (\(subject)) /AP << /N \(stream) 0 R >> >>"
            }
            objects[13] = "<< /Type /XObject /Subtype /Form /BBox [0 0 150 40] /Resources << >> /Length \(fill.utf8.count) >>\nstream\n\(fill)\nendstream"
            objects[14] = "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
            if stamp {
                objects[15] = "<< /Type /Annot /Subtype /Stamp /NM (seal) /Rect [250 20 400 60] /Contents (Stamped) /Name /Approved /AP << /N 8 0 R >> >>"
            }
        }
        return PDFFixture.serializeClassicPDF(objects: objects.mapValues { Data($0.utf8) }, rootObjNum: 1)
    }

    private func checkImports(_ page: PDFPage) throws {
        let boxes = page.annotations.filter { $0.type == "FreeText" }
        XCTAssertEqual(boxes.count, 2, "Empty text does not imply an abandoned annotation")
        XCTAssertEqual(boxes.filter { $0.hasAppearanceStream }.count, 2)
        let square = try XCTUnwrap(page.annotations.first { $0.type == "Square" })
        XCTAssertEqual(square.border?.dashPattern as? [Int], [7, 3])
        XCTAssertEqual(PDFDocumentSaver.AnnotationSnapshot.capture(from: square)?.uniqueName, "dashed")
        let note = try XCTUnwrap(page.annotations.first { $0.contents == "Original note" })
        XCTAssertEqual(note.iconType, .comment)
        XCTAssertNotNil(note.popup)
    }

    @discardableResult
    private func addIndependentMark(to page: PDFPage) -> PDFAnnotation {
        let mark = PDFAnnotation(bounds: CGRect(x: 430, y: 30, width: 100, height: 55), forType: .circle, withProperties: nil)
        mark.contents = "Added mark"
        mark.color = .red
        page.addAnnotation(mark)
        return mark
    }

    func testImportedAnnotationsWithPrivatePDFKitWriter() throws {
        let folder = FileManager.default.temporaryDirectory
        let source = folder.appendingPathComponent("ImportedControlInput.pdf")
        try importedAnnotations().write(to: source)
        let doc = try XCTUnwrap(PDFDocument(url: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        addIndependentMark(to: page)
        let url = folder.appendingPathComponent("ImportedControl.pdf")
        XCTAssertTrue(doc.write(to: url))
        let saved = try XCTUnwrap(PDFDocument(url: url))
        try checkImports(XCTUnwrap(saved.page(at: 0)))
    }

    func testImportedAnnotationsRemainIntactInViewerAndOnClose() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ImportedViewer.pdf")
        let original = importedAnnotations()
        try original.write(to: url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        try checkImports(page)
        XCTAssertEqual(try Data(contentsOf: url), original)
        addIndependentMark(to: page)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        try await Task.sleep(for: .milliseconds(250))
        try checkImports(page)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        let reopened = try XCTUnwrap(PDFDocument(url: url))
        let saved = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertTrue(saved.annotations.contains { $0.contents == "Added mark" })
        try checkImports(saved)
    }

    func testAnnotationOnlyPageHasNoSlideFrames() throws {
        let doc = try XCTUnwrap(PDFDocument(data: importedAnnotations()))
        let ref = try XCTUnwrap(doc.documentRef)
        let result = PDFSlideLayoutEngine.shared.detectHandoutGrid(in: ref, pdfDoc: doc)
        XCTAssertFalse(result.isMultiSlideHandout)
        try checkImports(XCTUnwrap(doc.page(at: 0)))
    }

    /// cacheDisplay alone can omit PDFKit's separate annotation layers. Check
    /// the composed window layers as well as the saved PDF and object contents.
    func testImportedAppearancesVisibleInWindowAfterCancel() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ImportedLayers.pdf")
        let input = try XCTUnwrap(PDFDocument(data: importedAnnotations()))
        let source = try XCTUnwrap(input.page(at: 0))
        let box = PDFAnnotation(bounds: CGRect(x: 350, y: 150, width: 180, height: 36), forType: .freeText, withProperties: nil)
        box.contents = "Keep me intact"
        box.font = NSFont.systemFont(ofSize: 14)
        box.fontColor = .black
        source.addAnnotation(box)
        XCTAssertTrue(input.write(to: url))
        let (window, view) = try await open(url)
        defer { window.close() }
        let frame = try XCTUnwrap(window.contentView?.superview)
        let page = try XCTUnwrap(view.document?.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let loaded = try XCTUnwrap(page.annotations.first { $0.contents == "Keep me intact" })
        let label = try XCTUnwrap(page.annotations.first { $0.contents == "Original label" })
        let empty = try XCTUnwrap(page.annotations.first { $0.type == "FreeText" && ($0.contents ?? "").isEmpty })

        for stage in ["Before", "After"] {
            if stage == "After" {
                for original in [label, loaded] {
                    overlay.startInlineEditing(for: original, on: page)
                    let editor = try XCTUnwrap(overlay.inlineTextView)
                    editor.insertText("Draft", replacementRange: NSRange(location: 0, length: 4))
                    overlay.endInlineEditing(commit: false)
                }
            }
            try await Task.sleep(for: .milliseconds(650))
            let name = "ImportedLayers" + stage
            _ = try snapshot(frame, name)
            let path = url.deletingLastPathComponent().appendingPathComponent(name + ".png")
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: path)))
            for item in [label, empty, loaded] {
                let rect = frame.convert(view.convert(item.bounds, from: page), from: view).insetBy(dx: 4, dy: 4)
                let top = frame.isFlipped ? rect.minY : frame.bounds.height - rect.maxY
                var green = 0, black = 0
                for y in stride(from: Int(top * 2), to: Int((top + rect.height) * 2), by: 3) where y >= 0 && y < image.pixelsHigh {
                    for x in stride(from: Int(rect.minX * 2), to: Int(rect.maxX * 2), by: 3) where x >= 0 && x < image.pixelsWide {
                        guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                        if color.greenComponent - color.redComponent > 0.2 && color.greenComponent > color.blueComponent { green += 1 }
                        if max(color.redComponent, color.greenComponent, color.blueComponent) < 0.25 { black += 1 }
                    }
                }
                print("QL_IMPORTED \(stage) \(item.contents ?? "") green=\(green) black=\(black) rect=\(rect) top=\(top)")
                if item === loaded { XCTAssertGreaterThan(black, 35, "Missing text after \(stage)") }
                else {
                    XCTAssertGreaterThan(green, 250, "Missing appearance after \(stage)")
                    XCTAssertLessThan(black, 5, "Text drawn over custom artwork")
                }
            }
        }
    }

    func testImportedAnnotationsSurviveIdleAutosave() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ImportedIdle.pdf")
        let original = importedAnnotations()
        try original.write(to: url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        addIndependentMark(to: page)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: page)
        // The file must already contain the edit while the window remains open.
        for _ in 0..<180 {
            try await Task.sleep(for: .milliseconds(100))
            if try Data(contentsOf: url) != original { break }
        }
        XCTAssertTrue(window.isVisible)
        let saved = try XCTUnwrap(PDFDocument(url: url))
        let revised = try XCTUnwrap(saved.page(at: 0))
        XCTAssertTrue(revised.annotations.contains { $0.contents == "Added mark" })
        try checkImports(revised)
    }

    func testDuplicateAnnotationsAreMatchedOnceAndRemovalSurvives() throws {
        let doc = try XCTUnwrap(PDFDocument(data: importedAnnotations()))
        let page = try XCTUnwrap(doc.page(at: 0))
        let first = addIndependentMark(to: page)
        let second = addIndependentMark(to: page)
        second.modificationDate = first.modificationDate
        let snapshots = try page.annotations.filter { !PDFDocumentSaver.AnnotationSnapshot.isNonInteractivePreserved($0) }
            .map { try XCTUnwrap(PDFDocumentSaver.AnnotationSnapshot.capture(from: $0)) }
        XCTAssertEqual(snapshots.last, snapshots.dropLast().last)
        PDFDocumentSaver.BackgroundDocumentMutationPlan.apply(snapshots, to: page)
        XCTAssertTrue(page.annotations.contains { $0 === first })
        XCTAssertTrue(page.annotations.contains { $0 === second })
        PDFDocumentSaver.BackgroundDocumentMutationPlan.apply(Array(snapshots.dropLast()), to: page)
        XCTAssertEqual(page.annotations.filter { $0.type == "Circle" }.count, 1)
        PDFDocumentSaver.BackgroundDocumentMutationPlan.apply(Array(snapshots.dropLast(2)), to: page)
        XCTAssertFalse(page.annotations.contains { $0.type == "Circle" })
        try checkImports(page)
    }

    func testImportedFreeTextCancelVisitAndUndoPreserveAppearance() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ImportedCancel.pdf")
        try importedAnnotations().write(to: url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let label = try XCTUnwrap(page.annotations.first { $0.contents == "Original label" })
        let empty = try XCTUnwrap(page.annotations.first { $0.type == "FreeText" && ($0.contents ?? "").isEmpty })
        overlay.startInlineEditing(for: empty, on: page)
        overlay.endInlineEditing(commit: true)
        XCTAssertTrue(page.annotations.contains { $0 === empty })
        overlay.startInlineEditing(for: label, on: page)
        let editor = try XCTUnwrap(overlay.inlineTextView)
        editor.insertText("Draft", replacementRange: NSRange(location: 0, length: 8))
        overlay.endInlineEditing(commit: false)
        XCTAssertTrue(page.annotations.contains { $0 === label })
        XCTAssertEqual(label.contents, "Original label")
        try checkImports(page)
        let undo = try XCTUnwrap(window.undoManager)
        overlay.startInlineEditing(for: label, on: page)
        let second = try XCTUnwrap(overlay.inlineTextView)
        second.insertText("New", replacementRange: NSRange(location: 0, length: 8))
        overlay.endInlineEditing(commit: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(page.annotations.contains { $0.contents == "New label" })
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertTrue(page.annotations.contains { $0 === label })
        try checkImports(page)
        undo.redo()
        XCTAssertTrue(page.annotations.contains { $0.contents == "New label" })
        undo.undo()
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        let saved = try XCTUnwrap(PDFDocument(url: url))
        try checkImports(XCTUnwrap(saved.page(at: 0)))
    }

    func testImportedAnnotationsSurviveBackgroundCopyAndResave() async throws {
        let folder = FileManager.default.temporaryDirectory
        let source = folder.appendingPathComponent("ImportedOriginal.pdf")
        let copy = folder.appendingPathComponent("ImportedCopy.pdf")
        let data = importedAnnotations()
        try data.write(to: source)
        for pass in 0...1 {
            let input = pass == 0 ? source : copy
            let doc = try XCTUnwrap(PDFDocument(url: input))
            let page = try XCTUnwrap(doc.page(at: 0))
            if pass == 0 {
                try checkImports(page)
                addIndependentMark(to: page)
            } else {
                let mark = try XCTUnwrap(page.annotations.first { $0.contents == "Added mark" })
                mark.contents = "Revised mark"
            }
            let plan = PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
                for: doc, sourceURL: input, password: nil, dirtyAnnotationPages: [0], dirtyRotationPages: [], outlineItems: nil)
            let write = try PDFDocumentSaver.prepareWrite(doc, to: copy, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: copy),
                                                         backgroundMutationPlan: plan)
            guard case .written = try await PDFDocumentSaver.completeWriteInBackground(write) else { return XCTFail("Superseded") }
            XCTAssertEqual(try Data(contentsOf: source), data)
            let reopened = try XCTUnwrap(PDFDocument(url: copy))
            let saved = try XCTUnwrap(reopened.page(at: 0))
            let marks = saved.annotations.filter { $0.type == "Circle" }
            XCTAssertEqual(marks.compactMap(\.contents), [pass == 0 ? "Added mark" : "Revised mark"])
            try Data(contentsOf: copy).write(to: folder.appendingPathComponent("ImportedPass\(pass).pdf"))
            try checkImports(saved)
        }
    }
}

// Phase 2 reopens every swap. Keep a copy of each output for independent readers.
extension IntegrationViewerTests {
    private func phaseTwoInput(_ name: String, extra: Bool = false, stamp: Bool = false) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pair\(name).pdf")
        try importedAnnotations(extraMarks: extra, stamp: stamp).write(to: url)
        return url
    }

    @discardableResult
    private func savePair(_ document: PDFDocument, at url: URL, as name: String,
                          direct: Bool = false, figureOnly: Bool = false, copy: URL? = nil) async throws -> PDFDocument {
        let target = copy ?? url
        let plan = direct ? nil : PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
            for: document, sourceURL: url, password: nil, dirtyAnnotationPages: figureOnly ? [] : [0],
            dirtyRotationPages: [], outlineItems: nil)
        let prepared = try PDFDocumentSaver.prepareWrite(
            document, to: target, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: target),
            hasPendingNonFigureEdits: !figureOnly, backgroundMutationPlan: plan)
        guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prepared) else {
            throw NSError(domain: "Unexpected superseded write", code: 1)
        }
        let destination = url.deletingLastPathComponent().appendingPathComponent("Pair\(name).pdf")
        try Data(contentsOf: target).write(to: destination)
        let result = try XCTUnwrap(PDFDocument(url: destination))
        print("QL_PAIR \(name) plan=\(plan != nil) " + (result.page(at: 0)?.annotations.map { "\($0.type ?? "?"):\($0.contents ?? "")" }.joined(separator: " ") ?? "no page"))
        return result
    }

    private func pairedNote(_ doc: PDFDocument, text: String?) throws {
        let annotations = try XCTUnwrap(doc.page(at: 0)).annotations
        let notes = annotations.filter { $0.type == "Text" }
        XCTAssertEqual(annotations.filter { $0.type == "Popup" }.count, text == nil ? 0 : 1)
        XCTAssertEqual(notes.compactMap(\.contents), text.map { [$0] } ?? [])
        if let note = notes.first {
            XCTAssertNotNil(note.popup)
            XCTAssertEqual(note.iconType, .comment)
            XCTAssertEqual(note.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String, "note")
        }
    }

    func testLinkedNoteEditsAndDeleteUndoAcrossSaves() async throws {
        let url = try phaseTwoInput("Working")
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let note = try XCTUnwrap(page.annotations.first { $0.type == "Text" })
        let engine = PDFAnnotationEngine.shared
        engine.updateAnnotationContents(note, text: "New comment")
        let edited = try await savePair(doc, at: url, as: "Edited")
        try pairedNote(edited, text: "New comment")
        let manager = UndoManager()
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        engine.removeAnnotation(note, from: page, undoManager: manager)
        manager.endUndoGrouping()
        let deleted = try await savePair(doc, at: url, as: "Deleted")
        try pairedNote(deleted, text: nil)
        manager.undo()
        let restored = try await savePair(doc, at: url, as: "Restored")
        try pairedNote(restored, text: "New comment")
        manager.redo()
        let redone = try await savePair(doc, at: url, as: "Redone")
        try pairedNote(redone, text: nil)
    }

    func testLinkedNamelessTwinsSurviveSelectiveRemoval() async throws {
        for index in [0, 1] {
            let url = try phaseTwoInput("Twins\(index)", extra: true)
            let doc = try XCTUnwrap(PDFDocument(url: url))
            let page = try XCTUnwrap(doc.page(at: 0))
            let twins = page.annotations.filter { $0.contents == "Twin" }
            guard twins.count == 2 else { return XCTFail("Missing overlapping marks") }
            PDFAnnotationEngine.shared.removeAnnotation(twins[index], from: page)
            let saved = try await savePair(doc, at: url, as: "Removed\(index)")
            let matches = try XCTUnwrap(saved.page(at: 0)).annotations.filter { $0.contents == "Twin" }
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(matches.first?.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/Subj")) as? String,
                           index == 0 ? "Red" : "Green")
        }
    }

    func testLinkedMixedStampAndPrivateWriterControl() async throws {
        for stamp in [false, true] {
            let prefix = stamp ? "Mixed" : "Control"
            let url = try phaseTwoInput(prefix + "Input", extra: true, stamp: stamp)
            let doc = try XCTUnwrap(PDFDocument(url: url))
            let page = try XCTUnwrap(doc.page(at: 0))
            let note = try XCTUnwrap(page.annotations.first { $0.type == "Text" })
            PDFAnnotationEngine.shared.updateAnnotationContents(note, text: "Amended")
            let result = try await savePair(doc, at: url, as: prefix + "Edit", direct: !stamp)
            try pairedNote(result, text: "Amended")
            PDFAnnotationEngine.shared.removeAnnotation(note, from: page)
            XCTAssertFalse(page.annotations.contains { $0.type == "Popup" })
            let deleted = try await savePair(doc, at: url, as: prefix + "Delete", direct: !stamp)
            try pairedNote(deleted, text: nil)
            XCTAssertEqual(deleted.page(at: 0)?.annotations.filter { $0.type == "Stamp" }.count, stamp ? 1 : 0)
        }
    }

    func testLinkedImportedTextUndoAfterSavedEdit() async throws {
        let url = try phaseTwoInput("Box")
        let (window, view) = try await open(url)
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)
        let page = try XCTUnwrap(doc.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let label = try XCTUnwrap(page.annotations.first { $0.contents == "Original label" })
        let undo = try XCTUnwrap(window.undoManager)
        overlay.startInlineEditing(for: label, on: page)
        let tv = try XCTUnwrap(overlay.inlineTextView)
        tv.insertText("New", replacementRange: NSRange(location: 0, length: 8))
        overlay.endInlineEditing(commit: true)
        try await Task.sleep(for: .milliseconds(180))
        let copy = url.deletingLastPathComponent().appendingPathComponent("PairBoxCopy.pdf")
        let edited = try await savePair(doc, at: url, as: "BoxEdit", copy: copy)
        let changed = try XCTUnwrap(edited.page(at: 0)?.annotations.first { $0.contents == "New label" })
        XCTAssertEqual(changed.border?.lineWidth ?? 0, 0)
        XCTAssertEqual(changed.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String, "foreign")
        undo.undo()
        XCTAssertTrue(page.annotations.contains { $0 === label })
        let restored = try await savePair(doc, at: url, as: "BoxUndo", copy: copy)
        try checkImports(XCTUnwrap(restored.page(at: 0)))
        undo.redo()
        let redone = try await savePair(doc, at: url, as: "BoxRedo", copy: copy)
        XCTAssertTrue(redone.page(at: 0)?.annotations.contains { $0.contents == "New label" } == true)
        XCTAssertEqual(try Data(contentsOf: url), importedAnnotations())
        undo.undo()
    }
}

extension IntegrationViewerTests {
    func testLinkedViewerRestoresOriginal() async throws {
        let url = try phaseTwoInput("Direct")
        let (window, view) = try await open(url)
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)
        let page = try XCTUnwrap(doc.page(at: 0))
        let note = try XCTUnwrap(page.annotations.first { $0.type == "Text" })
        let popup = try XCTUnwrap(note.popup)
        XCTAssertTrue(page.annotations.contains { $0 === popup })
        let raw = page.annotations
        PDFAnnotationEngine.shared.updateAnnotationContents(note, text: "Edited in viewer")
        let copy = url.deletingLastPathComponent().appendingPathComponent("PairDirectCopy.pdf")
        let revised = try await savePair(doc, at: url, as: "LiveEdit", copy: copy)
        try pairedNote(revised, text: "Edited in viewer")
        let manager = UndoManager()
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        PDFAnnotationEngine.shared.removeAnnotation(note, from: page, undoManager: manager)
        manager.endUndoGrouping()
        XCTAssertFalse(page.annotations.contains { $0.type == "Popup" })
        try await savePair(doc, at: url, as: "LiveDelete", copy: copy)
        manager.undo()
        XCTAssertEqual(page.annotations.map(ObjectIdentifier.init), raw.map(ObjectIdentifier.init))
        let restored = try await savePair(doc, at: url, as: "LiveUndo", copy: copy)
        try pairedNote(restored, text: "Edited in viewer")
        XCTAssertEqual(try Data(contentsOf: url), importedAnnotations())
    }

    func testLinkedPreviouslySavedFigureSurvivesNoteEdit() async throws {
        let url = try phaseTwoInput("WithImage", extra: true)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let store = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let page = try XCTUnwrap(doc.page(at: 0))
        let cg = PDFFixture.photoLikeImage(width: 120, height: 80)
        let size = CGSize(width: 104, height: 65)
        let image = NSImage(cgImage: cg, size: size)
        _ = try XCTUnwrap(store.insertImage(image, cgImage: cg, preferredPointSize: size, on: page,
                                            at: CGPoint(x: 500, y: 210), undoManager: nil))
        let saved = try await savePair(doc, at: url, as: "Figure", figureOnly: true)
        store.didCompleteDiskSave(savedURL: url, wasFullRewrite: false)
        let note = try XCTUnwrap(page.annotations.first { $0.type == "Text" })
        PDFAnnotationEngine.shared.updateAnnotationContents(note, text: "Figure note")
        let revised = try await savePair(doc, at: url, as: "FigureNote")
        try pairedNote(revised, text: "Figure note")
        for d in [saved, revised] {
            let p = try XCTUnwrap(d.page(at: 0))
            XCTAssertEqual(NativePDFExtractor.shared.imageHotspots(for: p, pageIndex: 0).count, 1)
        }
    }
}

extension IntegrationViewerTests {
    func testLinkedViewerSaveUndoAndRedoReopenDisk() async throws {
        let url = try phaseTwoInput("Session", extra: true, stamp: true)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let original = try XCTUnwrap(page.annotations.first { $0.contents == "Original label" })
        let undo = try XCTUnwrap(window.undoManager)
        PDFDocumentWindowManager.shared.refreshActiveViewer()
        for _ in 0..<60 where !ViewerCommandCenter.shared.hasActiveViewer {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(ViewerCommandCenter.shared.hasActiveViewer)
        func save(_ name: String, expecting text: String) async throws {
            let before = PDFDocumentSaver.DiskStamp(of: url)
            ViewerCommandCenter.shared.perform(.save)
            for _ in 0..<100 where PDFDocumentSaver.DiskStamp(of: url) == before {
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertNotEqual(before, PDFDocumentSaver.DiskStamp(of: url))
            let data = try Data(contentsOf: url)
            try data.write(to: url.deletingLastPathComponent().appendingPathComponent("PairSession\(name).pdf"))
            let saved = try XCTUnwrap(PDFDocument(data: data))
            let revised = try XCTUnwrap(saved.page(at: 0))
            XCTAssertEqual(revised.annotations.first { $0.value(forAnnotationKey: .name) as? String == "foreign" }?.contents, text)
            try pairedNote(saved, text: "Original note")
            try await Task.sleep(for: .milliseconds(120))
        }
        overlay.startInlineEditing(for: original, on: page)
        let tv = try XCTUnwrap(overlay.inlineTextView)
        tv.insertText("New", replacementRange: NSRange(location: 0, length: 8))
        overlay.endInlineEditing(commit: true)
        try await Task.sleep(for: .milliseconds(180))
        try await save("Edit", expecting: "New label")
        undo.undo()
        try await save("Undo", expecting: "Original label")
        undo.redo()
        try await save("Redo", expecting: "New label")
        undo.undo()
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        let saved = try XCTUnwrap(PDFDocument(url: url))
        try checkImports(XCTUnwrap(saved.page(at: 0)))
    }

    func testLinkedReplayAccumulatesOnlySuccessfulSwapsAcrossPages() async throws {
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("PairMultiple.pdf")
        try PDFFixture.linkedDocumentData().write(to: file)
        let doc = try XCTUnwrap(PDFDocument(url: file))
        let first = try XCTUnwrap(doc.page(at: 0))
        let second = try XCTUnwrap(doc.page(at: 1))
        func write(page: Int, outline: [PDFTOCItem]? = nil, reject: Bool = false, copy: Bool = false) async throws {
            let plan = try XCTUnwrap(PDFDocumentSaver.BackgroundDocumentMutationPlan.capture(
                for: doc, sourceURL: file, password: nil, dirtyAnnotationPages: [page],
                dirtyRotationPages: [page], outlineItems: outline))
            let target = copy ? dir.appendingPathComponent("PairMultipleCopy.pdf") : file
            let prepared = try PDFDocumentSaver.prepareWrite(doc, to: target, onlyIfUnchangedSince: PDFDocumentSaver.DiskStamp(of: target),
                                                             backgroundMutationPlan: plan, validating: { _ in !reject })
            guard case .written = try await PDFDocumentSaver.completeWriteInBackground(prepared) else { return XCTFail() }
        }
        let mark = addIndependentMark(to: first)
        first.rotation = 90
        try await write(page: 0, outline: [PDFTOCItem(title: "First", pageNumber: 1)])
        let saved = try Data(contentsOf: file)
        mark.contents = "Copy only"
        first.rotation = 180
        try await write(page: 0, copy: true)
        mark.contents = "Rejected"
        do {
            try await write(page: 0, reject: true)
            XCTFail("The validator must reject the write")
        } catch PDFDocumentSaver.SaveError.writtenFileDiffers {}
        XCTAssertEqual(saved, try Data(contentsOf: file))
        mark.contents = "Added mark"
        first.rotation = 90
        addIndependentMark(to: second).contents = "Next mark"
        try await write(page: 1)
        let result = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertEqual(result.page(at: 0)?.rotation, 90)
        XCTAssertEqual(result.page(at: 0)?.annotations.filter { $0.type == "Circle" }.compactMap(\.contents), ["Added mark"])
        XCTAssertEqual(result.page(at: 1)?.annotations.filter { $0.type == "Circle" }.compactMap(\.contents), ["Next mark"])
        XCTAssertEqual(result.outlineRoot?.child(at: 0)?.label, "First")
        XCTAssertEqual(PDFFixture.linkTargets(in: result), [2, 1])
    }
}

extension IntegrationViewerTests {
    func testLinkedFreshStickyNoteSavesAndDeletes() async throws {
        let url = try phaseTwoInput("FreshInput")
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let note = PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: 0, at: CGPoint(x: 410,y: 200), text: "Second")
        let saved = try await savePair(doc, at: url, as: "Fresh")
        XCTAssertEqual(saved.page(at: 0)?.annotations.filter { $0.type == "Text" }.compactMap(\.contents), ["Original note", "Second"])
        PDFAnnotationEngine.shared.removeAnnotation(note, from: page)
        let result = try await savePair(doc, at: url, as: "FreshRemoved")
        try pairedNote(result, text: "Original note")
    }
}

extension IntegrationViewerTests {
    func testLinkedClearingBoxCanUndoAfterSave() async throws {
        let url = try phaseTwoInput("Clear")
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.close() } }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        let original = try XCTUnwrap(page.annotations.first { $0.contents == "Original label" })
        let overlay = try XCTUnwrap(view.overlayView)
        let undo = try XCTUnwrap(window.undoManager)
        overlay.startInlineEditing(for: original, on: page)
        let tv = try XCTUnwrap(overlay.inlineTextView)
        tv.insertText("", replacementRange: NSRange(location: 0, length: tv.string.utf16.count))
        overlay.endInlineEditing(commit: true)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(page.annotations.contains { $0 === original })
        PDFDocumentWindowManager.shared.refreshActiveViewer()
        let before = PDFDocumentSaver.DiskStamp(of: url)
        ViewerCommandCenter.shared.perform(.save)
        for _ in 0..<100 where PDFDocumentSaver.DiskStamp(of: url) == before {
            try await Task.sleep(for: .milliseconds(35))
        }
        XCTAssertNotEqual(before, PDFDocumentSaver.DiskStamp(of: url))
        let data = try Data(contentsOf: url)
        try data.write(to: url.deletingLastPathComponent().appendingPathComponent("PairCleared.pdf"))
        let saved = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(saved.page(at: 0)?.annotations.filter { $0.type == "FreeText" }.count, 1)
        try await Task.sleep(for: .milliseconds(120))
        undo.undo()
        XCTAssertTrue(page.annotations.contains { $0 === original })
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        let result = try XCTUnwrap(PDFDocument(url: url))
        try checkImports(XCTUnwrap(result.page(at: 0)))
    }
}

extension IntegrationViewerTests {
    func testProtectedCloseWithAnotherViewerOpen() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ordinary = dir.appendingPathComponent("Ordinary.pdf")
        let restricted = dir.appendingPathComponent("ProtectedViewer6345.pdf")
        let page = PDFFixture.Page(text: [.init("ViewerCanary7216", at: CGPoint(x: 40, y: 300))],
                                   images: [.init(image: PDFFixture.photoLikeImage(),
                                                  rect: CGRect(x: 216, y: 102, width: 288, height: 192))])
        try PDFFixture.makeData(pages: [.init()]).write(to: ordinary)
        let bytes = PDFFixture.protectedData(pages: [page])
        try bytes.write(to: restricted)
        let (otherWindow, otherView) = try await open(ordinary)
        defer { otherWindow.close() }
        let otherDoc = try XCTUnwrap(otherView.document)
        let otherKey = SlideThumbnailCache.key(for: otherDoc)
        let (window, view) = try await open(restricted)
        defer { if window.isVisible { window.close() } }
        let doc = try XCTUnwrap(view.document)
        XCTAssertTrue(doc.isEncrypted)
        let reader = try XCTUnwrap(view.previewSource)
        let hits = await reader.search(query: "ViewerCanary7216", pageHotspots: [:], isFuzzy: false)
        XCTAssertEqual(hits.count, 1)
        let figures = await reader.imageHotspots(pageIndex: 0)
        let spot = try XCTUnwrap(figures?.first)
        let shown = try XCTUnwrap(doc.page(at: 0))
        let image = try XCTUnwrap(NativePDFExtractor.shared.extractImage(for: spot, on: shown))
        let key = SlideThumbnailCache.key(for: doc)
        SlideThumbnailCache.shared.set(image, for: key, pageIndex: 0)
        SlideThumbnailCache.shared.set(NSImage(size: NSSize(width: 10, height: 10)), for: otherKey, pageIndex: 7)
        view.hotspotsByPage = [0: [spot]]
        XCTAssertTrue(PDFDocumentWindowManager.shared.windowShouldClose(window))
        window.close()
        for _ in 0..<120 where view.document != nil { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(view.document)
        XCTAssertTrue(view.hotspots.isEmpty && view.hotspotsByPage.isEmpty)
        XCTAssertFalse(NativePDFExtractor.shared.hasCachedImage(for: spot, on: shown))
        XCTAssertNil(SlideThumbnailCache.shared.get(for: key, pageIndex: 0))
        XCTAssertNotNil(SlideThumbnailCache.shared.get(for: otherKey, pageIndex: 7))
        XCTAssertTrue(otherView.document === otherDoc)
        let late = await reader.search(query: "ViewerCanary7216", pageHotspots: [:], isFuzzy: false)
        let lateBoxes = await reader.imageHotspots(pageIndex: 0)
        XCTAssertTrue(late.isEmpty)
        XCTAssertNil(lateBoxes)
        XCTAssertEqual(try Data(contentsOf: restricted), bytes)
        print("QL_PRIVACY protected_view_detached=\(view.document == nil) other_open=\(otherView.document === otherDoc)")
    }
}

// Phase 7. Exercise the same page through the live layer tree and independent output paths.
extension IntegrationViewerTests {
    func testRenderingAcrossViewerSidebarPrintAndExport() async throws {
        let root = FileManager.default.temporaryDirectory
        func path(_ name: String) -> URL { root.appendingPathComponent("Render" + name) }
        let input = PDFFixture.makeData(pages: [
            .init(text: [.init("Visible control", at: CGPoint(x: 90, y: 300))]),
            .init(text: [.init("Other page", at: CGPoint(x: 90, y: 300))])
        ])
        try input.write(to: path("Input.pdf"))
        let (window, view) = try await open(path("Input.pdf"))
        defer { window.close() }
        let doc = try XCTUnwrap(view.document)
        let page = try XCTUnwrap(doc.page(at: 0))
        let overlay = try XCTUnwrap(view.overlayView)
        let mark = PDFAnnotation(bounds: CGRect(x: 80, y: 210, width: 180, height: 24),
                                 forType: .highlight, withProperties: nil)
        mark.color = NSColor(srgbRed: 1, green: 0.86, blue: 0, alpha: 1)
        mark.quadrilateralPoints = [NSPoint(x: 0, y: 24), NSPoint(x: 180, y: 24),
                                     NSPoint.zero, NSPoint(x: 180, y: 0)].map { NSValue(point: $0) }
        mark.shouldPrint = true
        mark.userName = "Fixture"
        page.addAnnotation(mark)
        let label = NativeFreeTextAnnotation(bounds: CGRect(x: 80, y: 80, width: 254, height: 50),
                                             forType: .freeText, withProperties: nil)
        label.contents = "Width 1280"
        label.userName = "Fixture"
        label.font = try XCTUnwrap(NSFont(name: "Courier", size: 24))
        label.fontColor = NSColor(srgbRed: 0.05, green: 0.12, blue: 0.82, alpha: 1)
        label.color = .clear
        let border = PDFBorder()
        border.lineWidth = 4
        label.border = border
        label.shouldPrint = true
        page.addAnnotation(label)
        view.forceRedrawAnnotations()
        overlay.needsDisplay = true
        let frame = try XCTUnwrap(window.contentView?.superview)
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let stage = dark ? "Dark" : "Light"
            try await Task.sleep(for: .milliseconds(700))
            _ = try snapshot(frame, "Render" + stage)
            // CALayer.render(in:) can omit the filtered markup group. Sample
            // its real colored child independently, without modifying the view.
            func highlight(_ layer: CALayer) -> CALayer? {
                if let color = layer.backgroundColor,
                   let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB),
                   rgb.redComponent > 0.9, rgb.greenComponent > 0.7, rgb.blueComponent < 0.1,
                   layer.frame == mark.bounds, !layer.isHidden, layer.opacity > 0 {
                    return layer
                }
                for child in layer.sublayers ?? [] {
                    if let found = highlight(child) { return found }
                }
                return nil
            }
            let ink = try XCTUnwrap(highlight(XCTUnwrap(frame.layer)))
            let context = try XCTUnwrap(CGContext(data: nil, width: 720, height: 405, bitsPerComponent: 8,
                bytesPerRow: 720 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(page.bounds(for: .mediaBox))
            context.translateBy(x: ink.frame.minX, y: ink.frame.minY)
            ink.render(in: context)
            try saveRendering(XCTUnwrap(context.makeImage()), at: path(stage + "Highlight.png"))
            print("QL_MARK", stage, "frame", ink.frame, "parent", ink.superlayer?.bounds ?? .null,
                  "filtered", ink.superlayer?.compositingFilter != nil)
            let rect = frame.convert(view.convert(page.bounds(for: .mediaBox), from: page), from: view)
            let y = frame.isFlipped ? rect.minY : frame.bounds.height - rect.maxY
            let pixels = CGRect(x: rect.minX * 2, y: y * 2, width: rect.width * 2, height: rect.height * 2)
            let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: path(stage + ".png"))))
            let crop = try XCTUnwrap(rep.cgImage?.cropping(to: pixels))
            try saveRendering(crop, at: path(stage + "Page.png"))
            print("QL_RENDER", stage, "rect", pixels, "scale", view.scaleFactor,
                  "appearance", view.effectiveAppearance.name.rawValue)
        }
        let thumb = NativeFreeTextAnnotation.withOffscreenRendering {
            page.thumbnail(of: CGSize(width: 440, height: 247.5), for: .mediaBox)
        }
        try saveRendering(XCTUnwrap(thumb.cgImage(forProposedRect: nil, context: nil, hints: nil)),
                          at: path("LiveThumb.png"))

        print("QL_RENDER export")
        let one = try XCTUnwrap(PDFPageEditing.singlePageData(for: page))
        try one.write(to: path("Single.pdf"))
        let exported = try XCTUnwrap(PDFDocument(data: one))
        XCTAssertEqual(exported.pageCount, 1)
        XCTAssertEqual(exported.page(at: 0)?.annotations.count, 2)
        XCTAssertTrue(page.document === doc)
        XCTAssertTrue(label.page === page)
        XCTAssertEqual(doc.pageCount, 2)
        XCTAssertFalse(NativeFreeTextAnnotation.isOffscreenRenderingOnCurrentThread)
        try PDFDocumentSaver.write(doc, to: path("Saved.pdf"))
        let reader = PDFBackgroundDocument(url: path("Saved.pdf"), cacheFolder: nil, searchCacheFolder: nil)
        let sidebar = await reader.thumbnail(pageIndex: 0)
        await reader.retire()
        try saveRendering(XCTUnwrap(sidebar), at: path("Sidebar.png"))

        // Obtain PDFKit's print view and render it into PDF data only. Never run a printer job.
        let info = NSPrintInfo(dictionary: [:])
        info.paperSize = PDFFixture.slideSize
        info.leftMargin = 0
        info.rightMargin = 0
        info.topMargin = 0
        info.bottomMargin = 0
        let operation = try XCTUnwrap(doc.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false))
        let printView = try XCTUnwrap(operation.view)
        var range = NSRange()
        XCTAssertTrue(printView.knowsPageRange(&range))
        XCTAssertEqual(range, NSRange(location: 1, length: 2))
        let buffer = NSMutableData()
        let pdfOnly = NSPrintOperation.pdfOperation(with: printView, inside: printView.bounds,
                                                   to: buffer, printInfo: info)
        pdfOnly.showsPrintPanel = false
        pdfOnly.showsProgressPanel = false
        XCTAssertTrue(pdfOnly.run())
        let printData = buffer as Data
        try printData.write(to: path("Print.pdf"))
        XCTAssertEqual(PDFDocument(data: printData)?.pageCount, 1)
        XCTAssertEqual(PDFDocument(data: printData)?.page(at: 0)?.bounds(for: .mediaBox).size, PDFFixture.slideSize)
        XCTAssertTrue(PDFDocument(data: printData)?.string?.contains("Visible control") == true)
        // A present FreeText dictionary is insufficient. Inspect the appearance on reopen.
        let savedThumb = try XCTUnwrap(exported.page(at: 0)).thumbnail(of: PDFFixture.slideSize, for: .mediaBox)
        let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(savedThumb.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        var blue = 0
        for y in 284..<321 {
            for x in 87..<300 {
                if let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.blueComponent - c.redComponent > 0.25 {
                    blue += 1
                }
            }
        }
        print("QL_RENDER exportedInk", blue)
        XCTAssertGreaterThan(blue, 80)
    }

    private func saveRendering(_ image: CGImage, at url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}

extension IntegrationViewerTests {
    func testNarrowSidebarRestoresWithoutPersistingAutomaticCollapse() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Narrow.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to: url)
        let (window, view) = try await open(url)
        defer { if window.isVisible { window.performClose(nil) } }
        func check(_ width: CGFloat, visible: Bool) async throws {
            window.setFrame(NSRect(x: 40, y: 40, width: width, height: 680), display: true)
            try await Task.sleep(for: .milliseconds(480))
            let canvas = view.convert(view.bounds, to: nil)
            print("QL_NARROW", width, canvas, window.subtitle)
            XCTAssertEqual(canvas.minX > 200, visible)
            XCTAssertGreaterThanOrEqual(canvas.width, visible ? 220 : width - 2)
            XCTAssertLessThanOrEqual(canvas.maxX, width + 1)
            XCTAssertEqual(view.viewerCoordinator?.parent.currentPageIndex, 1)
            XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 1)
            XCTAssertTrue(window.subtitle.hasPrefix("Page 2 of 2"))
        }
        try await Task.sleep(for: .milliseconds(400))
        ViewerCommandCenter.shared.perform(.nextPage)
        try await check(1200, visible: true)
        try await check(480, visible: false)
        try await check(748, visible: true)
        ViewerCommandCenter.shared.perform(.toggleSidebar)
        try await check(748, visible: false)
        try await check(480, visible: false)
        try await check(748, visible: false)
        ViewerCommandCenter.shared.perform(.toggleSidebar)
        try await check(748, visible: true)
        try await check(480, visible: false)
        ViewerCommandCenter.shared.perform(.toggleSidebar)
        try await check(480, visible: true)
        try await check(748, visible: true)
        try await check(480, visible: false)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertNotEqual(ViewerDocumentStateStore.load(for: url).isSidebarVisible, false)
    }
}

extension IntegrationViewerTests {
    // SwiftUI nodes can implement the selectors without conforming to NSAccessibilityProtocol.
    // Inspect only this test window. Keep the node until the caller performs its action.
    private struct WindowControl {
        let node: AnyObject
        let frame: NSRect
        let role: String
        func press() -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard node.responds(to: selector), let cls = object_getClass(node),
                  let method = class_getInstanceMethod(cls, selector) else { return false }
            typealias Action = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(method_getImplementation(method), to: Action.self)(node, selector)
        }
    }

    private func controls(in window: NSWindow) throws -> [String: WindowControl] {
        var found = [String: WindowControl]()
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: AnyObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            func read(_ key: String) -> AnyObject? {
                let selector = NSSelectorFromString(key)
                guard node.responds(to: selector) else { return nil }
                return node.perform(selector)?.takeUnretainedValue()
            }
            let role = read("accessibilityRole") as? String ?? ""
            let names = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { read($0) as? String }
            if role == "AXGroup" && names.contains("document") { return }
            let selector = NSSelectorFromString("accessibilityFrame")
            if node.responds(to: selector), let cls = object_getClass(node), let method = class_getInstanceMethod(cls, selector) {
                typealias Frame = @convention(c) (AnyObject, Selector) -> NSRect
                let frame = window.convertFromScreen(unsafeBitCast(method_getImplementation(method), to: Frame.self)(node, selector))
                if !frame.isEmpty {
                    for name in names where !name.isEmpty && (found[name] == nil || role == "AXButton") {
                        found[name] = WindowControl(node: node, frame: frame, role: role)
                    }
                }
            }
            for key in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder"] {
                for child in read(key) as? [AnyObject] ?? [] { walk(child) }
            }
            if let view = node as? NSView { view.subviews.forEach { walk($0) } }
        }
        let frame = try XCTUnwrap(window.contentView?.superview)
        walk(window)
        walk(frame)
        print("QL_CONTROLS", found.keys.sorted())
        return found
    }

    private func sendViewerKey(_ text: String, _ code: UInt16, _ window: NSWindow, flags: NSEvent.ModifierFlags = []) async throws {
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            // An inactive XCTest host can swallow queued field-editor events.
            // Exercise the actual first responder for text, Return and Escape.
            if let editor = window.firstResponder as? NSTextView, flags.isEmpty {
                if kind == .keyDown { editor.keyDown(with: key) }
                else { editor.keyUp(with: key) }
            } else {
                NSApp.postEvent(key, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(kind == .keyDown ? 80 : 300))
        }
        print("QL_EVENT", code, window.firstResponder.map { String(describing: type(of: $0)) } ?? "-", (window.firstResponder as? NSTextView)?.string.debugDescription ?? "-", window.subtitle)
    }

    func testNamedThumbnailAndOutlineActionsNavigate() async throws {
        // Ask only the current test application to expose its own accessibility tree.
        let attr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let original = try XCTUnwrap(NSApp.accessibilityAttributeValue(attr) as? NSNumber)
        XCTAssertTrue(NSApp.accessibilityIsAttributeSettable(attr))
        NSApp.accessibilitySetValue(true, forAttribute: attr)
        defer {
            NSApp.accessibilitySetValue(original, forAttribute: attr)
            XCTAssertEqual(NSApp.accessibilityAttributeValue(attr) as? NSNumber, original)
        }
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Headings.pdf")
        let doc = try XCTUnwrap(PDFDocument(data: RealWorldFixtureBuilder.stemAndTablePDFData()))
        let heading = PDFTOCItem(title: "Second section", pageNumber: 2, level: 0)
        XCTAssertTrue(PDFOutlineEngine.shared.embedTOC(in: doc, items: [heading], prepareForFileWrite: true))
        XCTAssertTrue(doc.write(to: url))
        let written = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(written.outlineRoot?.child(at: 0)?.label, "Second section")
        let (window, view) = try await open(url)
        defer { window.performClose(nil) }
        try await Task.sleep(for: .milliseconds(550))
        func press(_ name: String, page: Int) async throws {
            let control = try XCTUnwrap(controls(in: window)[name], name)
            XCTAssertEqual(control.role, "AXButton")
            XCTAssertTrue(NSRect(origin: .zero, size: window.frame.size).intersects(control.frame), name)
            XCTAssertTrue(control.press(), name)
            try await Task.sleep(for: .milliseconds(480))
            XCTAssertEqual(view.viewerCoordinator?.parent.currentPageIndex, page - 1)
            XCTAssertTrue(view.anchoredVisiblePage() === view.document?.page(at: page - 1))
            XCTAssertTrue(window.subtitle.hasPrefix("Page \(page) of 2"))
        }
        try await press("Second section, page 2", page: 2)
        try await press("Thumbnails", page: 2)
        try await press("Page 1", page: 1)
        try await press("Page 2", page: 2)
        try await press("Previous Page", page: 1)
        try await press("Next Page", page: 2)
        try await press("Bookmark this page", page: 2)
        XCTAssertEqual(ViewerDocumentStateStore.load(for: url).bookmarkedPages, [1])
        try await press("Remove bookmark", page: 2)
        XCTAssertEqual(ViewerDocumentStateStore.load(for: url).bookmarkedPages, [])
    }

    func testPageFieldTakesFocusAndReleasesLetterShortcuts() async throws {
        let dir = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Pager.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to: url)
        let (window, view) = try await open(url)
        defer { window.performClose(nil) }
        for width: CGFloat in [1200, 480] {
            window.setFrame(NSRect(x: 40, y: 40, width: width, height: 680), display: true)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(window.makeFirstResponder(view))
            try await sendViewerKey("g", 5, window, flags: [.command, .option])
            print("QL_PAGER", width, window.firstResponder.map { String(describing: type(of: $0)) } ?? "-")
            guard let editor = window.firstResponder as? NSTextView else {
                XCTFail("Page field did not acquire focus at width \(width)")
                try await sendViewerKey("\u{1b}", 53, window)
                continue
            }
            try await sendViewerKey("e", 14, window)
            XCTAssertFalse(view.isImageEditModeActive)
            XCTAssertTrue(editor.string.contains("e"))
            let desired = width == 1200 ? 2 : 1
            editor.insertText("\(desired)", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(editor.string, "\(desired)")
            try await sendViewerKey("\r", 36, window)
            XCTAssertEqual(view.viewerCoordinator?.parent.currentPageIndex, desired - 1)
            XCTAssertTrue(view.anchoredVisiblePage() === view.document?.page(at: desired - 1))
            try await sendViewerKey("g", 5, window, flags: [.command, .option])
            let cancelling = try XCTUnwrap(window.firstResponder as? NSTextView)
            cancelling.insertText(desired == 1 ? "2" : "1", replacementRange: cancelling.selectedRange())
            try await sendViewerKey("\u{1b}", 53, window)
            XCTAssertEqual(view.viewerCoordinator?.parent.currentPageIndex, desired - 1)
            try await sendViewerKey("s", 1, window)
            XCTAssertTrue(view.isSnipModeActive)
            try await sendViewerKey("\u{1b}", 53, window)
            XCTAssertFalse(view.isSnipModeActive)
        }
    }
}
