import AppKit
import SwiftUI
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class RegressionViewportTests: XCTestCase {
    private final class Cursor { var index = 0 }

    private func viewer() -> (CustomPDFView, PDFKitRepresentedView.Coordinator, Cursor) {
        let document = PDFFixture.makeInteractiveDocument(pages: (1...12).map {
            PDFFixture.Page(text: [.init("Slide \($0)", at: CGPoint(x: 40, y: 310))])
        })
        let cursor = Cursor()
        let wrapper = PDFKitRepresentedView(document: document,
            currentPageIndex: Binding(get: { cursor.index }, set: { cursor.index = $0 }), isContinuousScroll: true)
        let coordinator = wrapper.makeCoordinator()
        let view = CustomPDFView(frame: CGRect(x: 0, y: 0, width: 860, height: 520))
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.document = document
        view.layoutSubtreeIfNeeded()
        view.viewerCoordinator = coordinator
        return (view, coordinator, cursor)
    }

    func testExplicitRefitReconcilesAfterSuppressedViewportNotifications() async throws {
        let (view, coordinator, cursor) = viewer()
        let ninth = try XCTUnwrap(view.document?.page(at: 8))
        view.go(to: ninth)
        // No new page-change notification after restoring the anchor.
        view.applySmartScale(for: ninth)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(PDFKitRepresentedView.Coordinator.visiblePageIndex(of: view), 8)
        XCTAssertEqual(cursor.index, 8)
        XCTAssertEqual(coordinator.lastRequestedPageIndex, 8)
    }

    func testDiscardedReportCannotSuppressReturnToTheSamePage() async throws {
        let (view, coordinator, cursor) = viewer()
        let ninth = try XCTUnwrap(view.document?.page(at: 8))
        let third = try XCTUnwrap(view.document?.page(at: 2))
        view.go(to: ninth)
        coordinator.syncCurrentPageFromViewport(view)
        view.go(to: third)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(cursor.index, 0)
        view.go(to: ninth)
        coordinator.syncCurrentPageFromViewport(view)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(cursor.index, 8)
    }

    func testQueuedViewportReportCannotReplaceNewerPageRequest() async throws {
        let (view, coordinator, cursor) = viewer()
        view.go(to: try XCTUnwrap(view.document?.page(at: 8)))
        coordinator.syncCurrentPageFromViewport(view)
        cursor.index = 3
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(cursor.index, 3)
    }

    func testVisibleEmptyBackgroundReceivesPreviewWithoutChangingDocument() async throws {
        let (view, coordinator, _) = viewer()
        defer { withExtendedLifetime(coordinator) {} }
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        let page = try XCTUnwrap(view.document?.page(at: 0))
        view.go(to: page)
        view.applySmartScale(for: page)
        try await Task.sleep(for: .milliseconds(720))
        func find(_ layer: CALayer) -> CALayer? {
            if layer.name?.contains("page index 0") == true {
                return layer.sublayers?.first(where: { $0.name == "backgroundLayer" })
            }
            for sub in layer.sublayers ?? [] { if let found = find(sub) { return found } }
            return nil
        }
        let root = try XCTUnwrap(view.documentView?.layer)
        let background = try XCTUnwrap(find(root))
        let token = NativePDFPage.currentRenderToken(for: page)
        background.contents = nil
        view.syncVisibleEditedPageBackgrounds()
        for _ in 0..<60 where background.contents == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let image = try XCTUnwrap(background.contents as? NSImage)
        XCTAssertEqual(image.size.width / image.size.height, background.bounds.width / background.bounds.height, accuracy: 0.01)
        XCTAssertEqual(NativePDFPage.currentRenderToken(for: page), token)
        XCTAssertEqual(page.string?.trimmingCharacters(in: .whitespacesAndNewlines), "Slide 1")
    }
}

extension RegressionViewportTests {
    func testNavigationInterruptsMagnificationAndResize() async throws {
        for mode in [PDFDisplayMode.singlePage, .singlePageContinuous] {
            let (view, coordinator, cursor) = viewer()
            view.displayMode = mode
            let target = try XCTUnwrap(view.document?.page(at: 6))
            view.beginLiveMagnify()
            view.beginLiveMagnify() // Both the view and the scroll view can announce a pinch.
            view.scaleFactor *= 1.1
            XCTAssertTrue(view.isPreservingViewportAnchor)
            view.go(to: target)
            view.applySmartScale(for: target)
            coordinator.syncCurrentPageFromViewport(view)
            XCTAssertFalse(view.isPreservingViewportAnchor, "Jump must not wait for a missing end event")
            view.endLiveMagnify()
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertTrue(view.anchoredVisiblePage() === target)
            XCTAssertEqual(cursor.index, 6)

            view.viewWillStartLiveResize()
            let other = try XCTUnwrap(view.document?.page(at: 3))
            view.go(to: PDFDestination(page: other, at: CGPoint(x: 0, y: other.bounds(for: .mediaBox).maxY)))
            view.applySmartScale(for: other)
            view.viewDidEndLiveResize()
            XCTAssertTrue(view.anchoredVisiblePage() === other)
            XCTAssertFalse(view.isPreservingViewportAnchor)
        }
    }

    func testNavigationSupersedesAnimatedFit() async throws {
        for smart in [true, false] {
            let (view, coordinator, cursor) = viewer()
            let target = try XCTUnwrap(view.document?.page(at: 8))
            view.scaleFactor = 2
            if smart { view.applySmartScale(animated: true) } else { view.fitToWidth(animated: true) }
            XCTAssertTrue(view.isPreservingViewportAnchor)
            view.go(to: target)
            view.applySmartScale(for: target)
            coordinator.syncCurrentPageFromViewport(view)
            try await Task.sleep(for: .milliseconds(460))
            XCTAssertFalse(view.isPreservingViewportAnchor)
            XCTAssertFalse(view.isApplyingSmartScale)
            XCTAssertTrue(view.anchoredVisiblePage() === target)
            XCTAssertEqual(cursor.index, 8)
        }
    }

    func testOldFitCompletionCannotReleaseNewPinch() async throws {
        let (view, coordinator, _) = viewer()
        defer { withExtendedLifetime(coordinator) {} }
        view.scaleFactor = 2
        view.applySmartScale(animated: true)
        XCTAssertTrue(view.isPreservingViewportAnchor)
        view.document = PDFFixture.makeInteractiveDocument(pages: [.init(text: [.init("Replacement", at: .init(x: 80, y: 80))])])
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.isPreservingViewportAnchor)
        view.beginLiveMagnify()
        XCTAssertTrue(view.isPreservingViewportAnchor)
        try await Task.sleep(for: .milliseconds(460))
        XCTAssertTrue(view.isPreservingViewportAnchor)
        view.endLiveMagnify()
        XCTAssertFalse(view.isPreservingViewportAnchor)
    }

    func testPinchRetainsReadingPointUntilInterruptedByLiveScroll() throws {
        let (view, coordinator, _) = viewer()
        defer { withExtendedLifetime(coordinator) {} }
        let page = try XCTUnwrap(view.document?.page(at: 4))
        view.go(to: page)
        view.applySmartScale(for: page)
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let original = view.convert(center, to: page)
        view.beginLiveMagnify()
        view.scaleFactor *= 1.2
        view.endLiveMagnify()
        let after = view.convert(center, to: page)
        XCTAssertLessThan(hypot(original.x - after.x, original.y - after.y), 3)
        XCTAssertFalse(view.isPreservingViewportAnchor)
        view.beginLiveMagnify()
        view.setLiveScrolling(true)
        XCTAssertFalse(view.isPreservingViewportAnchor)
        view.endLiveMagnify()
        view.setLiveScrolling(false)
    }
}
