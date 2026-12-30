import PDFKit
import XCTest
@testable import ExtractInteract

/// Which page the viewer calls "the current one".
///
/// Two sides used to answer this differently. The side that reported the page read the one under
/// the middle of the viewport; the side that jumped to a page compared against PDFKit's own
/// `currentPage`, the topmost visible one. In continuous scroll those differ by one for most of a
/// page, so the jumper permanently believed the viewer was in the wrong place and a stale index
/// arriving from SwiftUI was read as a request to go somewhere — which is what dragged the
/// document backwards under the pointer and jumped a whole page when a tool was switched off.
@MainActor
final class ViewerPageSyncTests: XCTestCase {

    private func makeView(pages: Int) -> (CustomPDFView, PDFDocument) {
        let fixturePages = (0..<pages).map { index in
            PDFFixture.Page(text: [
                PDFFixture.TextRun("Page \(index + 1)", at: CGPoint(x: 60, y: 400), fontSize: 24)
            ])
        }
        let document = PDFFixture.makeDocument(pages: fixturePages)
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.autoScales = false
        view.scaleFactor = 1.0
        view.document = document
        view.layoutSubtreeIfNeeded()
        return (view, document)
    }

    func testTheVisiblePageIsTheOneUnderTheMiddleOfTheViewport() throws {
        let (view, document) = makeView(pages: 6)

        guard let fourth = document.page(at: 3) else { return XCTFail("fixture has no fourth page") }
        view.go(to: fourth)
        view.layoutSubtreeIfNeeded()

        let midpointPage = view.page(for: CGPoint(x: view.bounds.midX, y: view.bounds.midY), nearest: true)
        let reported = PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view)

        XCTAssertNotNil(reported, "the viewer must be able to name the page it is showing")
        XCTAssertEqual(
            reported, midpointPage.map { document.index(for: $0) },
            "the page the viewer reports has to be the page it measures, or the reporter and the jumper fight"
        )
    }

    func testASinglePageViewerNamesPDFKitsOwnCurrentPage() throws {
        let (view, document) = makeView(pages: 4)

        view.displayMode = .singlePage
        guard let third = document.page(at: 2) else { return XCTFail("fixture has no third page") }
        view.go(to: third)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
            view.currentPage.map { document.index(for: $0) },
            "outside continuous scroll there is only one page on screen, and it is PDFKit's own"
        )
    }

    func testAViewWithNoDocumentNamesNoPage() throws {
        let view = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertNil(
            PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
            "with nothing open there is no current page, and no index to act on"
        )
    }

    func testZoomInOutAndFitKeepCurrentPageAndReadingPointAnchored() throws {
        let (view, document) = makeView(pages: 80)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        let targetPageIndex = 45
        let targetPage = try XCTUnwrap(document.page(at: targetPageIndex))
        view.go(to: targetPage)
        view.applySmartScale(for: targetPage, animated: false)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let initialCenterPage = try XCTUnwrap(view.anchoredVisiblePage())
        XCTAssertEqual(document.index(for: initialCenterPage), targetPageIndex)
        let initialAnchorPt = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: targetPage)

        // Repeated zoom-in and zoom-out must never throw the viewport onto another page.
        for _ in 0..<4 {
            view.zoomIn(nil)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
                targetPageIndex,
                "zoomIn must stay on page \(targetPageIndex + 1)"
            )
        }
        for _ in 0..<5 {
            view.zoomOut(nil)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
                targetPageIndex,
                "zoomOut must stay on page \(targetPageIndex + 1)"
            )
        }

        view.fitToWidth(animated: false)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)

        view.applySmartScale(animated: false)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)

        let finalAnchorPt = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: targetPage)
        XCTAssertLessThan(
            hypot(finalAnchorPt.x - initialAnchorPt.x, finalAnchorPt.y - initialAnchorPt.y),
            35.0,
            "the reading point under the viewport center should remain anchored after zoom round-trip"
        )
    }

    func testResizingViewFrameKeepsCurrentPageAnchoredInSmartFitAndManualZoom() throws {
        let (view, document) = makeView(pages: 80)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        window.contentView = view
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        let targetPageIndex = 45
        let targetPage = try XCTUnwrap(document.page(at: targetPageIndex))
        view.isSmartFitActive = true
        view.go(to: targetPage)
        view.applySmartScale(for: targetPage, animated: false)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        // Simulated live drag resize in Smart Fit mode.
        view.viewWillStartLiveResize()
        for size in [NSSize(width: 680, height: 500), NSSize(width: 520, height: 420), NSSize(width: 1120, height: 780), NSSize(width: 820, height: 600)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
                targetPageIndex,
                "live resize to \(size) with Smart Fit on must keep page \(targetPageIndex + 1)"
            )
        }
        view.viewDidEndLiveResize()
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)

        // Non-live frame resize (e.g. sidebar or search bar toggle) with manual zoom.
        view.isSmartFitActive = false
        view.zoomIn(nil)
        view.zoomIn(nil)
        for size in [NSSize(width: 620, height: 480), NSSize(width: 980, height: 700), NSSize(width: 740, height: 540)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(
                PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view),
                targetPageIndex,
                "manual zoom resize to \(size) must keep page \(targetPageIndex + 1)"
            )
        }
    }

    func testTogglingDisplayModePreservesCurrentPage() throws {
        let (view, document) = makeView(pages: 40)
        let targetPageIndex = 24
        let targetPage = try XCTUnwrap(document.page(at: targetPageIndex))
        view.go(to: targetPage)
        view.layoutSubtreeIfNeeded()

        view.performAnchoredViewportChange {
            view.displayMode = .singlePage
        }
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)

        view.performAnchoredViewportChange {
            view.displayMode = .singlePageContinuous
        }
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)
    }

    func testSetDisplayModeAnchoredPreservesPageAndSmartFit() throws {
        let (view, document) = makeView(pages: 40)
        let targetPageIndex = 19
        let targetPage = try XCTUnwrap(document.page(at: targetPageIndex))
        view.isSmartFitActive = true
        view.go(to: targetPage)
        view.applySmartScale(for: targetPage, animated: false)
        view.layoutSubtreeIfNeeded()

        view.setDisplayModeAnchored(.singlePage, smartFit: true)
        XCTAssertEqual(view.displayMode, .singlePage)
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)
        XCTAssertFalse(view.isApplyingSmartScale)

        view.setDisplayModeAnchored(.singlePageContinuous, smartFit: true)
        XCTAssertEqual(view.displayMode, .singlePageContinuous)
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), targetPageIndex)
        XCTAssertFalse(view.isApplyingSmartScale)
    }
}
