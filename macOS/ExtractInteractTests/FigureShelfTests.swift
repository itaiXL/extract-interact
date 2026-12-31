import SwiftUI
import XCTest
@testable import ExtractInteract

/// The figure shelf strip and the text-copy formatting that goes with collecting material.
@MainActor
final class FigureShelfTests: XCTestCase {

    private func makeItems(_ count: Int) -> [FigureShelfItem] {
        (0..<count).map { index in
            FigureShelfItem(
                id: UUID(),
                image: NSImage(cgImage: PDFFixture.photoLikeImage(), size: NSSize(width: 240, height: 160)),
                pageIndex: index * 3,
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("figure-\(index).png")
            )
        }
    }

    func testShelfRendersItsFiguresAndControls() throws {
        let host = NSHostingView(rootView: FigureShelfView(items: makeItems(3)).frame(width: 760))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 69)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractTests-shelf.png"))

        XCTAssertEqual(host.fittingSize.height, 69, accuracy: 2, "the strip has a fixed, compact height")
        // A thumbnail shows the fixture image, which is strongly coloured; the bar around it is not.
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let sample = try XCTUnwrap(rep.colorAt(x: Int(110 * scale), y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        let spread = max(sample.redComponent, sample.greenComponent, sample.blueComponent)
            - min(sample.redComponent, sample.greenComponent, sample.blueComponent)
        XCTAssertGreaterThan(spread, 0.15, "a figure thumbnail should be drawn near the left of the strip")
    }

    func testCopiedTextIsUnchangedUnlessASourceLineIsWanted() {
        let url = URL(fileURLWithPath: "/tmp/Cardiology Lecture 4.pdf")
        XCTAssertEqual(
            HotspotCopyFormatter.text("Mitral stenosis", documentURL: url, pageIndex: 11, includeSource: false),
            "Mitral stenosis"
        )
        XCTAssertEqual(
            HotspotCopyFormatter.text("Mitral stenosis", documentURL: url, pageIndex: 11, includeSource: true),
            "Mitral stenosis\n— Cardiology Lecture 4, p. 12"
        )
        XCTAssertEqual(
            HotspotCopyFormatter.text("Mitral stenosis", documentURL: nil, pageIndex: 0, includeSource: true),
            "Mitral stenosis\n— p. 1"
        )
    }
}
