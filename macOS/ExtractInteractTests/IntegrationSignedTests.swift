import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Open the synthetic two-page sample bundled in the test target.
@MainActor
final class IntegrationSignedTests: XCTestCase {
    func testOpenEventBuildsARealViewerAndRoutesCommands() async throws {
        let url = try XCTUnwrap(
            Bundle(for: IntegrationSignedTests.self).url(forResource: "ViewerPages", withExtension: "pdf")
        )
        let prior = NativePDFExtractor.debugPasteboardOverride
        let board = NSPasteboard.withUniqueName()
        NativePDFExtractor.debugPasteboardOverride = board
        DebugAutomationHarness.isAutomationMode = true
        defer {
            NativePDFExtractor.debugPasteboardOverride = prior
            board.releaseGlobally()
            DebugAutomationHarness.isAutomationMode = false
        }
        XCTAssertTrue(NativePDFExtractor.activePasteboard === board)
        let start = CFAbsoluteTimeGetCurrent()
        AppDelegate().application(NSApp, open: [url])
        let window = try XCTUnwrap(NSApp.windows.first { $0.representedURL == url })
        defer { window.close() }
        for _ in 0..<100 where window.subtitle != "Page 1 of 2" {
            try await Task.sleep(for: .milliseconds(50))
        }
        print("QL_SIGNED open_to_title_ms=\(Int(1000*(CFAbsoluteTimeGetCurrent()-start))) toolbar=\(window.toolbar?.items.count ?? 0) subtitle=\(window.subtitle)")
        XCTAssertEqual(window.subtitle,"Page 1 of 2")
        XCTAssertTrue(PDFDocumentWindowManager.isViewerWindow(window))
        XCTAssertNotNil(window.toolbar)
        PDFDocumentWindowManager.shared.refreshActiveViewer()
        print("QL_SIGNED has_active_at_title=\(ViewerCommandCenter.shared.hasActiveViewer) visible=\(window.isVisible)")
        for _ in 0..<60 where !ViewerCommandCenter.shared.hasActiveViewer { try await Task.sleep(for:.milliseconds(30)) }
        XCTAssertTrue(ViewerCommandCenter.shared.hasActiveViewer)
        print("QL_SIGNED active_ms=\(Int(1000*(CFAbsoluteTimeGetCurrent()-start)))")
        ViewerCommandCenter.shared.perform(.nextPage)
        for _ in 0..<40 where window.subtitle != "Page 2 of 2" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(window.subtitle, "Page 2 of 2")
        XCTAssertTrue(PDFDocumentWindowManager.shared.windowShouldClose(window))
    }
}
