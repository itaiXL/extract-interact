import PDFKit
import XCTest
@testable import ExtractInteract

/// The standalone viewer window: a standard window whose title and toolbar come from the viewer.
@MainActor
final class ViewerWindowTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testViewerWindowHasARealToolbarAndTheDocumentsNameAndPageInItsTitleBar() throws {
        let url = folder.appendingPathComponent("Cardiology Lecture.pdf")
        let pages = (1...3).map { PDFFixture.Page(text: [.init("Slide \($0)", at: CGPoint(x: 60, y: 300))]) }
        try PDFFixture.makeData(pages: pages).write(to: url)

        let window = PDFDocumentWindowManager.shared.makeViewerWindow(for: url)
        defer { window.close() }
        window.setFrame(NSRect(x: 0, y: 0, width: 1100, height: 700), display: false)
        window.orderBack(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))

        XCTAssertTrue(PDFDocumentWindowManager.isViewerWindow(window))
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView), "content sits below a normal title bar")
        XCTAssertEqual(window.title, "Cardiology Lecture.pdf")
        XCTAssertEqual(window.subtitle, "Page 1 of 3")
        let toolbar = try XCTUnwrap(window.toolbar, "the viewer's toolbar should be installed in the window")
        XCTAssertGreaterThanOrEqual(toolbar.items.count, 8, "sidebar, pager, zoom, view, markup, bookmark, find, actions")

        if let frameView = window.contentView?.superview,
           let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractTests-window.png"))
        }
    }

    func testLargeDocumentToolbarItemsDoNotOverlapAndSidebarShowsLabels() throws {
        let url = folder.appendingPathComponent("SAM_Large_Fixture.pdf")
        let outlinePages = (1...1200).map { i in
            PDFFixture.Page(text: [.init("Slide \(i) topic overview", at: CGPoint(x: 60, y: 300))])
        }
        let doc = PDFFixture.makeDocument(pages: outlinePages)
        let tocItems = (0..<6).map { chapter in
            PDFTOCItem(
                title: "\(chapter + 1). Section Heading \(chapter + 1)",
                pageNumber: chapter * 200 + 1,
                level: 0
            )
        }
        XCTAssertTrue(PDFOutlineEngine.shared.embedTOC(in: doc, items: tocItems, prepareForFileWrite: true))
        XCTAssertTrue(doc.write(to: url))
        try ViewerDocumentStateStore.save(ViewerDocumentState(lastPageIndex: 1128), for: url)

        let window = PDFDocumentWindowManager.shared.makeViewerWindow(for: url)
        defer { window.close() }
        window.setFrame(NSRect(x: 0, y: 0, width: 1120, height: 700), display: true)
        window.orderBack(nil)

        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline && window.subtitle != "Page 1129 of 1200" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        // Let async toolbar re-layout pass settle after totalPages transitions from 1 to 1200.
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        window.contentView?.superview?.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.title, "SAM_Large_Fixture.pdf")
        XCTAssertEqual(window.subtitle, "Page 1129 of 1200")

        let toolbar = try XCTUnwrap(window.toolbar)
        let visibleFrames: [(id: String, frame: NSRect)] = toolbar.items.compactMap { item in
            guard let view = item.view, !view.isHiddenOrHasHiddenAncestor, view.window === window else { return nil }
            let frameInWindow = view.convert(view.bounds, to: nil)
            guard frameInWindow.width > 0 else { return nil }
            return (item.itemIdentifier.rawValue, frameInWindow)
        }
        .sorted { $0.frame.minX < $1.frame.minX }

        XCTAssertGreaterThanOrEqual(visibleFrames.count, 4, "Expected visible toolbar items in window")
        for i in 1..<visibleFrames.count {
            let prev = visibleFrames[i - 1]
            let curr = visibleFrames[i]
            XCTAssertLessThanOrEqual(
                prev.frame.maxX,
                curr.frame.minX + 1.0,
                "Toolbar item \(prev.id) (\(prev.frame)) must not overlap \(curr.id) (\(curr.frame))"
            )
        }

        // Verify none of the left-side navigation items encroach onto the title text field.
        if let frameView = window.contentView?.superview {
            var titleFields: [NSRect] = []
            func findTitleFields(_ view: NSView) {
                if let tf = view as? NSTextField, tf.stringValue.contains("SAM_Large_Fixture") {
                    titleFields.append(tf.convert(tf.bounds, to: nil))
                }
                for sub in view.subviews { findTitleFields(sub) }
            }
            findTitleFields(frameView)
            if let titleRect = titleFields.first {
                for item in visibleFrames where item.frame.minX < titleRect.midX {
                    XCTAssertLessThanOrEqual(
                        item.frame.maxX,
                        titleRect.minX + 1.0,
                        "Toolbar item \(item.id) (\(item.frame)) must not overlap window title (\(titleRect))"
                    )
                }
            }

            // Verify sidebar split pane width and single-line Smart TOC + full text tabs via Accessibility tree.
            var leadingSidebarWidth: CGFloat?
            func findSplitWidth(_ view: NSView) {
                if let split = view as? NSSplitView, let firstPane = split.arrangedSubviews.first {
                    leadingSidebarWidth = firstPane.frame.width
                    return
                }
                for sub in view.subviews {
                    findSplitWidth(sub)
                    if leadingSidebarWidth != nil { return }
                }
            }
            findSplitWidth(frameView)
            if let sidebarW = leadingSidebarWidth {
                XCTAssertGreaterThanOrEqual(sidebarW, 250.0, "Sidebar must open wide enough to show full text tabs, got \(sidebarW)")
            } else {
                XCTFail("Expected NSSplitView in standalone viewer window")
            }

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
            if let content = window.contentView {
                walkAX(content)
            }
            if let embedRect = axFrames["Embed"], !embedRect.isEmpty {
                XCTAssertLessThanOrEqual(embedRect.height, 34.0, "Outline header row must stay single-line, got \(embedRect)")
                XCTAssertGreaterThanOrEqual(embedRect.minX, 120.0, "Embed menu must sit to the right of Smart TOC / + / clipboard buttons, got \(embedRect)")
            } else {
                XCTFail("Expected Embed popup control in Outline header, found: \(axFrames.keys.sorted())")
            }

            if let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                if let pngData = rep.representation(using: .png, properties: [:]) {
                    try? pngData.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractTests-window-large.png"))
                    let attachment = XCTAttachment(data: pngData, uniformTypeIdentifier: "public.png")
                    attachment.name = "window-large"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }
}
