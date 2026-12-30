import AppKit
import AVFoundation
import PDFKit
import XCTest
@testable import ExtractInteract

@MainActor
final class VisualScenarioTests: XCTestCase {

    private var folder: URL!
    private var outputDir: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
        outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtractInteractVisualScenarios", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DebugAutomationHarness.isAutomationMode = false
        try? FileManager.default.removeItem(at: folder)
    }

    /// Phase 0 verification: opens a real ExtractInteract viewer window behind active apps,
    /// drives hover + Edit Mode + click + figure copy via private pasteboard, records a real MP4
    /// + PNG keyframes, and verifies zero focus steal and zero `NSPasteboard.general` mutation.
    func testPhase0HarnessRecordsNonIntrusiveMP4WithoutTouchingClipboardOrFocus() async throws {
        let pdfURL = folder.appendingPathComponent("Phase0HarnessFixture.pdf")
        try RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData().write(to: pdfURL)

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "00-phase0-harness-baseline",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        // Window must remain off-focus (`orderBack`) so the user's Mac desktop is never hijacked.
        XCTAssertFalse(driver.window.isKeyWindow, "Automation window must never steal key focus")
        XCTAssertFalse(NSApp.isActive, "Automation must never activate the app over user windows")
        XCTAssertTrue(NativePDFExtractor.activePasteboard === driver.privatePasteboard, "Automation must isolate pasteboard off NSPasteboard.general")

        await waitForHotspots(on: driver.pdfView, pageIndex: 0, minCount: 2, using: driver)
        _ = await driver.recordCheckpoint("initial-read-mode")

        // Enter Edit Mode via 'e'
        await driver.pressKey("e", keyCode: 14, badge: "E (Edit Mode)")
        await driver.stepRunLoop(for: 0.4)
        _ = await driver.recordCheckpoint("edit-mode-entered")

        // Hover and click the inner figure at (440, 230) in PDF space
        if let innerPt = driver.windowPoint(forPagePoint: CGPoint(x: 440, y: 230), pageIndex: 0) {
            await driver.moveMouse(to: innerPt, duration: 0.35)
            await driver.click(at: innerPt)
            await driver.stepRunLoop(for: 0.4)
        }
        _ = await driver.recordCheckpoint("clicked-inner-figure-baseline")

        // Copy via Cmd+C (must go ONLY to private pasteboard without touching the user's system NSPasteboard.general!)
        let privateChangesBefore = driver.privatePasteboard.changeCount
        await driver.pressKey("c", keyCode: 8, modifiers: .command, badge: "⌘C")
        await driver.stepRunLoop(for: 0.4)

        XCTAssertGreaterThan(driver.privatePasteboard.changeCount, privateChangesBefore, "Copied figure must land in the isolated private pasteboard")
        XCTAssertNotNil(
            driver.privatePasteboard.data(forType: .png) ?? driver.privatePasteboard.data(forType: .tiff),
            "Private pasteboard should hold copied image bytes"
        )

        let telemetry = await driver.finish()
        let videoPath = try XCTUnwrap(telemetry.videoPath)
        let videoURL = URL(fileURLWithPath: videoPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoPath))
        let attrs = try FileManager.default.attributesOfItem(atPath: videoPath)
        let size = (attrs[.size] as? Int64) ?? 0
        XCTAssertGreaterThan(size, 5_000, "Recorded MP4 should contain real video frames")
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 10)
        XCTAssertEqual(telemetry.checkpoints.count, 3)

        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertFalse(tracks.isEmpty, "MP4 must contain a valid video track")

        attachScenarioArtifacts(telemetry)
        print("PHASE0_BACKEND=\(telemetry.captureBackend) FRAMES=\(telemetry.frameCount) BYTES=\(size)")
    }

    // MARK: - Helpers

    private func attachScenarioArtifacts(_ telemetry: DebugAutomationHarness.ScenarioTelemetry) {
        if let videoPath = telemetry.videoPath {
            let videoURL = URL(fileURLWithPath: videoPath)
            let videoAttachment = XCTAttachment(contentsOfFile: videoURL)
            videoAttachment.name = "\(telemetry.scenarioName).mp4"
            videoAttachment.lifetime = .keepAlways
            add(videoAttachment)
        }
        for kf in telemetry.keyframePaths {
            let kfURL = URL(fileURLWithPath: kf)
            let att = XCTAttachment(contentsOfFile: kfURL)
            att.name = kfURL.lastPathComponent
            att.lifetime = .keepAlways
            add(att)
        }
        let telemetryURL = outputDir.appendingPathComponent("\(telemetry.scenarioName)-telemetry.json")
        if FileManager.default.fileExists(atPath: telemetryURL.path) {
            let tAtt = XCTAttachment(contentsOfFile: telemetryURL)
            tAtt.name = telemetryURL.lastPathComponent
            tAtt.lifetime = .keepAlways
            add(tAtt)
        }
    }

    private func waitForHotspots(on pdfView: CustomPDFView?, pageIndex: Int = 0, minCount: Int = 1, using driver: DebugAutomationHarness.WindowDriver) async {
        for _ in 0..<25 {
            if (pdfView?.hotspotsForPage(pageIndex).count ?? 0) >= minCount {
                return
            }
            await driver.stepRunLoop(for: 0.1)
        }
    }

    // MARK: - Phase 2 Visual Scenarios 01-04

    func testScenario01OverlappingFiguresAndClampedHandles() async throws {
        let pdfURL = folder.appendingPathComponent("Scenario01.pdf")
        try RealWorldFixtureBuilder.overlappingFullPageAndInnerFigurePDFData().write(to: pdfURL)

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "01-phase5-overlapping-figures-and-handles",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        await waitForHotspots(on: driver.pdfView, pageIndex: 0, minCount: 2, using: driver)
        await driver.pressKey("e", keyCode: 14, badge: "E (Edit Mode)")
        await driver.stepRunLoop(for: 0.35)

        // Click background edge away from text & inner figure to track the full-page background figure.
        if let bgPt = driver.windowPoint(forPagePoint: CGPoint(x: 80, y: 80), pageIndex: 0) {
            await driver.click(at: bgPt)
            await driver.stepRunLoop(for: 0.35)
        }
        _ = await driver.recordCheckpoint("full-page-tracked")

        // Hover and click the overlapping inner figure centered at (440, 230).
        if let innerPt = driver.windowPoint(forPagePoint: CGPoint(x: 440, y: 230), pageIndex: 0) {
            await driver.moveMouse(to: innerPt, duration: 0.25)
            await driver.click(at: innerPt)
            await driver.stepRunLoop(for: 0.35)

            if let doc = driver.pdfView?.document,
               let store = PDFImageLayerStore.store(for: doc),
               let selectedID = driver.overlayView?.selectedImageItemID,
               let item = store.nonDeletedItems(onPage: 0).first(where: { $0.id == selectedID }) {
                XCTAssertLessThan(item.rect.width, 300, "Inner figure must be selected instead of full-page 720pt background")
            }
        }
        _ = await driver.recordCheckpoint("inner-figure-selected")

        if let startPt = driver.windowPoint(forPagePoint: CGPoint(x: 440, y: 230), pageIndex: 0),
           let endPt = driver.windowPoint(forPagePoint: CGPoint(x: 480, y: 230), pageIndex: 0) {
            await driver.drag(from: startPt, to: endPt, duration: 0.35)
            await driver.stepRunLoop(for: 0.35)
        }
        _ = await driver.recordCheckpoint("inner-figure-moved")

        let telemetry = await driver.finish()
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 8)
        attachScenarioArtifacts(telemetry)
    }

    func testScenario02EditModeSingleClickTextAndArrows() async throws {
        let pdfURL = folder.appendingPathComponent("Scenario02.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to: pdfURL)

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "02-edit-mode-single-click-text-and-arrows",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        await driver.stepRunLoop(for: 0.4)
        await driver.pressKey("e", keyCode: 14, badge: "E (Edit Mode)")
        await driver.stepRunLoop(for: 0.35)

        // Single-click "Alpha target word and second target word here" at (120, 206).
        if let linePt = driver.windowPoint(forPagePoint: CGPoint(x: 120, y: 206), pageIndex: 0) {
            await driver.click(at: linePt)
            await driver.stepRunLoop(for: 0.35)
        }
        XCTAssertNotNil(driver.overlayView?.inlineTextView, "Single-click on text in Edit Mode must open inline editor")
        _ = await driver.recordCheckpoint("inline-editor-opened")

        // Down arrow moves directly to the next line ("Another target occurrence on the same page").
        await driver.pressKey("\u{F701}", keyCode: 125, badge: "↓ Next Line")
        await driver.stepRunLoop(for: 0.35)
        let tvString = driver.overlayView?.inlineTextView?.string ?? ""
        XCTAssertTrue(tvString.contains("Another target"), "Down arrow must navigate into the next line block; got '\(tvString)'")
        _ = await driver.recordCheckpoint("arrow-down-next-line")

        // Esc closes inline editor cleanly.
        await driver.pressKey("\u{1B}", keyCode: 53, badge: "Esc")
        await driver.stepRunLoop(for: 0.3)
        XCTAssertNil(driver.overlayView?.inlineTextView, "Esc must dismiss inline text editor")
        _ = await driver.recordCheckpoint("esc-closed")

        let telemetry = await driver.finish()
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 8)
        attachScenarioArtifacts(telemetry)
    }

    func testScenario03LinksScrollAndSmartFit() async throws {
        let pdfURL = folder.appendingPathComponent("Scenario03.pdf")
        try PDFFixture.linkedDocumentData().write(to: pdfURL)

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "03-links-scroll-and-smart-fit",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        await driver.stepRunLoop(for: 0.4)
        let pdfView = try XCTUnwrap(driver.pdfView)
        let doc = try XCTUnwrap(pdfView.document)
        XCTAssertEqual(pdfView.currentPage.map { doc.index(for: $0) }, 0)

        // Click link at [60 140 160 160] targeting page 2 (index 1).
        if let linkPt = driver.windowPoint(forPagePoint: CGPoint(x: 110, y: 150), pageIndex: 0) {
            await driver.click(at: linkPt)
            await driver.stepRunLoop(for: 0.5)
        }
        XCTAssertEqual(pdfView.currentPage.map { doc.index(for: $0) }, 1, "Clicking internal link must navigate to page 2")
        _ = await driver.recordCheckpoint("link-jumped-to-page-2")

        // Wait longer to confirm SwiftUI updateNSView does NOT bounce back to page 1.
        await driver.stepRunLoop(for: 0.6)
        XCTAssertEqual(pdfView.currentPage.map { doc.index(for: $0) }, 1, "Viewport must remain on page 2 without SwiftUI snap-back")
        _ = await driver.recordCheckpoint("stayed-on-page-2")

        let telemetry = await driver.finish()
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 8)
        attachScenarioArtifacts(telemetry)
    }

    func testScenario04HighlightNotesAndFreeTextEsc() async throws {
        let pdfURL = folder.appendingPathComponent("Scenario04.pdf")
        try RealWorldFixtureBuilder.stemAndTablePDFData().write(to: pdfURL)
        let doc = try XCTUnwrap(PDFDocument(url: pdfURL))
        let page = try XCTUnwrap(doc.page(at: 0))

        let highlight = PDFAnnotation(bounds: CGRect(x: 60, y: 196, width: 180, height: 22), forType: .highlight, withProperties: nil)
        highlight.color = .systemYellow
        highlight.contents = "Check dosage"
        highlight.userName = "Fixture"
        highlight.quadrilateralPoints = [
            NSValue(point: NSPoint(x: 0, y: 22)),
            NSValue(point: NSPoint(x: 180, y: 22)),
            NSValue(point: NSPoint(x: 0, y: 0)),
            NSValue(point: NSPoint(x: 180, y: 0))
        ]
        page.addAnnotation(highlight)

        let freeText = PDFAnnotation(bounds: CGRect(x: 380, y: 80, width: 180, height: 36), forType: .freeText, withProperties: nil)
        freeText.contents = "Keep me intact"
        freeText.userName = "Fixture"
        freeText.font = NSFont.systemFont(ofSize: 14)
        freeText.fontColor = .black
        page.addAnnotation(freeText)
        XCTAssertTrue(doc.write(to: pdfURL))

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "04-highlight-notes-and-freetext-esc",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        await driver.stepRunLoop(for: 0.4)

        let livePage = try XCTUnwrap(driver.pdfView?.document?.page(at: 0))
        func traceEditor(_ stage: String) {
            let responder = driver.window.firstResponder.map { String(describing: type(of: $0)) } ?? "-"
            let editor = driver.overlayView?.inlineTextView
            let box = livePage.annotations.first { $0.type == "FreeText" }
            let note = livePage.annotations.first { $0.type == "Highlight" }
            print("QL_ESCAPE", stage, "responder", responder, "editMode", driver.pdfView?.isImageEditModeActive == true,
                  "editor", editor != nil, "focused", editor != nil && driver.window.firstResponder === editor,
                  "draftTyped", editor?.string.contains("DRAFT") == true, "liveDraft", box?.contents?.contains("DRAFT") == true,
                  "noteChanged", note?.contents != "Check dosage")
        }
        // In Read Mode, click the yellow highlight to open its floating note card.
        if let hiPt = driver.windowPoint(forPagePoint: CGPoint(x: 120, y: 207), pageIndex: 0) {
            await driver.click(at: hiPt)
            await driver.stepRunLoop(for: 0.4)
        }
        traceEditor("note")
        _ = await driver.recordCheckpoint("highlight-note-opened")

        // Preserve the original E event with the note open. When a text field
        // owns focus, this types into the note instead of entering Edit Mode.
        await driver.pressKey("e", keyCode: 14, badge: "E (Edit Mode)")
        await driver.stepRunLoop(for: 0.35)

        traceEditor("afterE")
        if let ftPt = driver.windowPoint(forPagePoint: CGPoint(x: 450, y: 98), pageIndex: 0) {
            await driver.click(at: ftPt, clickCount: 2)
            await driver.stepRunLoop(for: 0.35)
        }
        XCTAssertNotNil(driver.overlayView?.inlineTextView, "Double-clicking FreeText must open the inline editor")

        traceEditor("start")
        let editing = try XCTUnwrap(driver.overlayView?.inlineTextView)
        XCTAssertTrue(driver.window.firstResponder === editing)
        await driver.typeText("DRAFT")
        await driver.stepRunLoop(for: 0.25)

        traceEditor("beforeEscape")
        XCTAssertTrue(driver.overlayView?.inlineTextView === editing)
        XCTAssertTrue(driver.window.firstResponder === editing)
        let beforeEscape = try Data(contentsOf: pdfURL)
        let prior = try XCTUnwrap(PDFDocument(data: beforeEscape))
        let onDisk = prior.page(at: 0)?.annotations.first { $0.type == "FreeText" }
        print("QL_ESCAPE beforeDisk draft", onDisk?.contents?.contains("DRAFT") == true)
        XCTAssertEqual(onDisk?.contents, "Keep me intact")
        try beforeEscape.write(to: outputDir.appendingPathComponent("EscapeBefore.pdf"))
        XCTAssertEqual(driver.overlayView?.inlineTextView?.string.contains("DRAFT"), true)
        await driver.pressKey("\u{1B}", keyCode: 53, badge: "Esc")
        await driver.stepRunLoop(for: 0.35)

        traceEditor("afterEscape")
        XCTAssertNil(driver.overlayView?.inlineTextView, "Esc must close FreeText inline editor")
        let liveFreeText = driver.pdfView?.document?.page(at: 0)?.annotations.first(where: { $0.type == "FreeText" })
        XCTAssertEqual(liveFreeText?.contents, "Keep me intact", "Esc on FreeText must restore pre-edit contents")
        _ = await driver.recordCheckpoint("freetext-esc-restored")
        // An unchanged file would pass a reopen assertion even if Save never ran.
        // Require a separate new control mark to survive the viewer's real save.
        let proof = PDFAnnotation(bounds: CGRect(x: 24, y: 28, width: 16, height: 16),
                                  forType: .circle, withProperties: nil)
        proof.contents = "After Escape"
        proof.userName = "Fixture"
        livePage.addAnnotation(proof)
        NotificationCenter.default.post(name: .PDFAnnotationsDidChange, object: livePage)
        let beforeSave = PDFDocumentSaver.DiskStamp(of: pdfURL)
        PDFDocumentWindowManager.shared.refreshActiveViewer()
        XCTAssertTrue(ViewerCommandCenter.shared.hasActiveViewer)
        ViewerCommandCenter.shared.perform(.save)
        for _ in 0..<100 where PDFDocumentSaver.DiskStamp(of: pdfURL) == beforeSave {
            try await Task.sleep(for: .milliseconds(35))
        }
        XCTAssertNotEqual(PDFDocumentSaver.DiskStamp(of: pdfURL), beforeSave)
        let bytes = try Data(contentsOf: pdfURL)
        try bytes.write(to: outputDir.appendingPathComponent("EscapeReopen.pdf"))
        let reopened = try XCTUnwrap(PDFDocument(data: bytes))
        let savedBox = reopened.page(at: 0)?.annotations.first { $0.type == "FreeText" }
        print("QL_ESCAPE disk changed", PDFDocumentSaver.DiskStamp(of: pdfURL) != beforeSave,
              "diskDraft", savedBox?.contents?.contains("DRAFT") == true)
        XCTAssertEqual(savedBox?.contents, "Keep me intact")
        XCTAssertTrue(reopened.page(at: 0)?.annotations.contains { $0.contents == "After Escape" } == true)

        let telemetry = await driver.finish()
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 8)
        attachScenarioArtifacts(telemetry)
    }

    func testScenario05_LayeringAndTransparentBg() async throws {
        let pdfURL = folder.appendingPathComponent("Scenario05.pdf")

        // Create a white-bordered red/blue badge diagram image so Transparent Bg visually strips its white frame
        let imgW = 96
        let imgH = 96
        var rgba = [UInt8](repeating: 255, count: imgW * imgH * 4)
        for y in 0..<imgH {
            for x in 0..<imgW {
                let dx = Double(x) - 47.5
                let dy = Double(y) - 47.5
                let dist = hypot(dx, dy)
                let o = (y * imgW + x) * 4
                if dist <= 32.0 {
                    rgba[o] = 215
                    rgba[o + 1] = 55
                    rgba[o + 2] = 65
                    rgba[o + 3] = 255
                }
            }
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let badgeCG = try XCTUnwrap(CGImage(
            width: imgW,
            height: imgH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: imgW * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(rgba) as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let jpegData = try XCTUnwrap(NSBitmapImageRep(cgImage: badgeCG).representation(using: .jpeg, properties: [.compressionFactor: 0.96]))

        let stream = """
        0.92 0.94 0.98 rg
        0 0 720 405 re f
        0.08 0.10 0.14 rg
        BT /F1 34 Tf 1 0 0 1 90 190 Tm (LAYER ORDER TEST) Tj ET
        q 140 0 0 140 480 130 cm /Im1 Do Q
        """
        let imgObj = Data("<< /Type /XObject /Subtype /Image /Width \(imgW) /Height \(imgH) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length \(jpegData.count) >>\nstream\n".utf8) + jpegData + Data("\nendstream".utf8)
        let pdfData = RealWorldFixtureBuilder.serializeClassicPDF(
            objects: [
                1: Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
                2: Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
                3: Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 720 405] /Resources << /Font << /F1 4 0 R >> /XObject << /Im1 5 0 R >> >> /Contents 6 0 R >>".utf8),
                4: Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>".utf8),
                5: imgObj,
                6: Data("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream".utf8)
            ],
            rootObjNum: 1
        )
        try pdfData.write(to: pdfURL)

        let driver = try await DebugAutomationHarness.shared.beginWindowScenario(
            name: "05-layering-and-transparent-bg",
            pdfURL: pdfURL,
            outputDirectory: outputDir
        )
        defer { driver.window.close() }

        await waitForHotspots(on: driver.pdfView, pageIndex: 0, minCount: 1, using: driver)
        await driver.pressKey("e", keyCode: 14, badge: "E (Edit Mode)")
        await driver.stepRunLoop(for: 0.35)

        let liveDoc = try XCTUnwrap(driver.pdfView?.document)
        let store = try XCTUnwrap(PDFImageLayerStore.store(for: liveDoc))
        func traceFigure(_ stage: String) {
            let item = store.nonDeletedItems(onPage: 0).first
            print("QL_FIGURE", stage, "edit", driver.pdfView?.isImageEditModeActive == true,
                  "selected", driver.overlayView?.selectedImageItemID != nil, "rect", item?.rect ?? .zero,
                  "replacement", item?.hasCustomImageReplacement == true, "order", item?.layerPlacement.rawValue ?? "-")
        }
        // Click the figure to select it and bring up the floating selection pill
        let figPt = try XCTUnwrap(driver.windowPoint(forPagePoint: CGPoint(x: 550, y: 200), pageIndex: 0))
        await driver.click(at: figPt)
        await driver.stepRunLoop(for: 0.35)
        traceFigure("figure-selected-action-bar")
        let selectedID = try XCTUnwrap(driver.overlayView?.selectedImageItemID)
        func selected() throws -> ImageLayerItem {
            XCTAssertEqual(driver.overlayView?.selectedImageItemID, selectedID)
            return try XCTUnwrap(store.item(id: selectedID, onPage: 0))
        }
        let initial = try selected()
        XCTAssertEqual(initial.rect.midX, 550, accuracy: 0.5)
        XCTAssertEqual(initial.rect.midY, 200, accuracy: 0.5)
        XCTAssertFalse(initial.hasCustomImageReplacement)
        _ = await driver.recordCheckpoint("figure-selected-action-bar")

        // Click "Transparent Bg" in the floating action bar
        let overlay = try XCTUnwrap(driver.overlayView)
        let tBtn = try XCTUnwrap(overlay.selectionActionBarButtons().first(where: { $0.action == .transparentBg }))
        let tBtnWindow = overlay.convert(CGPoint(x: tBtn.rect.midX, y: tBtn.rect.midY), to: nil)
        await driver.click(at: tBtnWindow)
        await driver.stepRunLoop(for: 0.45)
        traceFigure("transparent-bg-applied")
        let transparent = try selected()
        XCTAssertTrue(transparent.hasCustomImageReplacement)
        XCTAssertEqual(transparent.rect, initial.rect)
        _ = await driver.recordCheckpoint("transparent-bg-applied")

        // Drag the transparent circle over the bold "LAYER ORDER TEST" headline
        let dragStart = try XCTUnwrap(driver.windowPoint(forPagePoint: CGPoint(x: 550, y: 200), pageIndex: 0))
        let dragEnd = try XCTUnwrap(driver.windowPoint(forPagePoint: CGPoint(x: 240, y: 200), pageIndex: 0))
        print("QL_FIGURE window", dragStart, dragEnd)
        // A missed down can enter PDFKit's synchronous selection loop before
        // the driver can send its drag and up. Fail with the pre-drag evidence.
        guard transparent.rect.contains(CGPoint(x: 550, y: 200)),
              let parent = overlay.superview,
              overlay.hitTest(parent.convert(dragStart, from: nil)) === overlay else {
            XCTFail("Expected the selected badge under the drag start")
            _ = await driver.finish()
            return
        }
        var delivered = [NSEvent.EventType]()
        await driver.drag(from: dragStart, to: dragEnd, duration: 0.4) { event, returned in
            if returned {
                delivered.append(event.type)
                print("QL_DRAG returned", event.type.rawValue, "candidate", overlay.dragCandidateImageItemID != nil,
                      "dragging", overlay.isDraggingImageItem)
            } else {
                let hit = driver.window.contentView?.hitTest(event.locationInWindow)
                print("QL_DRAG send", event.type.rawValue, event.locationInWindow, "target",
                      hit.map { String(describing: type(of: $0)) } ?? "-")
            }
        }
        await driver.stepRunLoop(for: 0.45)
        traceFigure("dragged-over-headline")
        XCTAssertEqual(delivered, [.leftMouseDown] + Array(repeating: .leftMouseDragged, count: 13) + [.leftMouseUp])
        let moved = try selected()
        XCTAssertEqual(moved.rect.midX, 240, accuracy: 0.5)
        // Page center snap on this 405 pt high fixture.
        XCTAssertEqual(moved.rect.midY, 202.5, accuracy: 0.5)
        XCTAssertFalse(moved.hiddenDuringDrag)
        _ = await driver.recordCheckpoint("dragged-over-headline")

        // Send behind text (Option+Shift+Cmd+[)
        await driver.pressKey("[", keyCode: 33, modifiers: [.command, .option, .shift], badge: "⌥⇧⌘[ Behind")
        await driver.stepRunLoop(for: 0.45)
        traceFigure("sent-behind-headline")
        XCTAssertEqual(try selected().layerPlacement, .behindContent)
        XCTAssertEqual(try selected().rect, moved.rect)
        _ = await driver.recordCheckpoint("sent-behind-headline")

        // Bring to front (Option+Shift+Cmd+])
        await driver.pressKey("]", keyCode: 30, modifiers: [.command, .option, .shift], badge: "⌥⇧⌘] Front")
        await driver.stepRunLoop(for: 0.45)
        traceFigure("brought-to-front-over-headline")
        XCTAssertEqual(try selected().layerPlacement, .inFrontOfContent)
        XCTAssertEqual(try selected().rect, moved.rect)
        _ = await driver.recordCheckpoint("brought-to-front-over-headline")

        let telemetry = await driver.finish()
        XCTAssertGreaterThanOrEqual(telemetry.frameCount, 8)
        attachScenarioArtifacts(telemetry)
    }
}
