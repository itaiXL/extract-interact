import AppKit
import PDFKit
import XCTest
@testable import ExtractInteract

/// Reproducible edits on generated files. Every step uses a new viewer session.
@MainActor
final class RandomizedSaveTests: XCTestCase {
    private struct Sequence {
        var state: UInt64
        mutating func pick(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % limit
        }
    }

    private func corpus() -> [Data] {
        [
            PDFFixture.makeData(pages: (1...4).map { .init(text: [.init("Lesson \($0)", at: CGPoint(x: 26, y: 190))]) }),
            PDFFixture.linkedDocumentData(headings: ["Opening", "Middle", "End"]),
            PDFFixture.rotatedSlideData(),
            PDFFixture.matteDiagramPDFData(),
            RealWorldFixtureBuilder.rotatedSlideWithFormXObjectPDFData(),
            RealWorldFixtureBuilder.stemAndTablePDFData(),
            RealWorldFixtureBuilder.hebrewRTLPDFData(),
            RealWorldFixtureBuilder.scannedOCRAnd16BitAndDiagonalClipPDFData()
        ]
    }

    func testSeededSaveCloseAndReopenAcrossLayouts() async throws {
        let root = try PDFFixture.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        for (caseID, bytes) in corpus().enumerated() {
            var random = Sequence(state: UInt64(30519 + caseID))
            let input = root.appendingPathComponent("input-\(caseID).pdf")
            try bytes.write(to: input)
            let original = try XCTUnwrap(PDFDocument(data: bytes))
            let count = original.pageCount
            XCTAssertGreaterThan(count, 0)
            var expected = Array(repeating: [String](), count: count)
            for step in 0..<8 {
                let page = random.pick(count)
                let add = expected[page].isEmpty || random.pick(3) != 0
                let label = "Mark-\(caseID)-\(step)"
                let mode = (random.pick(3) + step) % 3
                let remove = add ? nil : expected[page].remove(at: random.pick(expected[page].count))
                if add { expected[page].append(label) }
                let kind = random.pick(3)
                try await editThenClose(input, pageIndex: page, step: step, label: label,
                                        remove: remove, saveMode: mode, kind: kind)
                let reopened = try XCTUnwrap(PDFDocument(data: Data(contentsOf: input)))
                XCTAssertEqual(reopened.pageCount, count)
                for i in 0..<count {
                    let result = try XCTUnwrap(reopened.page(at: i))
                    XCTAssertEqual(result.rotation, original.page(at: i)?.rotation)
                    XCTAssertEqual(result.bounds(for: .mediaBox), original.page(at: i)?.bounds(for: .mediaBox))
                    let marks = result.annotations.filter { $0.contents?.hasPrefix("Mark-") == true && $0.type != "Popup" }
                    XCTAssertEqual(marks.compactMap(\.contents).sorted(), expected[i].sorted(), label)
                    XCTAssertTrue(marks.allSatisfy { ($0.userName ?? "").isEmpty })
                }
            }
        }
    }

    private func editThenClose(_ url: URL, pageIndex: Int, step: Int, label: String,
                               remove: String?, saveMode: Int, kind: Int) async throws {
        let viewer = NativePDFDocumentViewer(fileURL: url)
        let state = viewer.docState
        let doc = try XCTUnwrap(PDFDocument(url: url))
        _ = PDFImageLayerStore.configureDocument(doc, sourceURL: url)
        let canvas = CustomPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let window = NSWindow(contentRect: canvas.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        state.primaryPDFView = canvas
        state.pdfDocument = doc
        state.saveLedger.knownStamp = try XCTUnwrap(PDFDocumentSaver.DiskStamp(of: url))
        viewer.registerViewerSession()
        let manager = PDFDocumentWindowManager.shared
        defer {
            state.autoSaveTask?.cancel()
            manager.unregisterSession(id: state.sessionID)
            window.close()
        }
        let page = try XCTUnwrap(doc.page(at: pageIndex))
        let point = CGPoint(x: 55 + (step % 4) * 100, y: 55 + (step / 4) * 72)
        if let remove {
            let old = try XCTUnwrap(page.annotations.first { $0.contents == remove && $0.type != "Popup" })
            page.removeAnnotation(old)
        } else if kind == 0 {
            PDFAnnotationEngine.shared.addStickyNote(to: page, pageIndex: pageIndex, at: point, text: label)
        } else if kind == 1 {
            PDFAnnotationEngine.shared.addFreeTextBox(to: page, pageIndex: pageIndex, at: point, text: label)
        } else {
            let square = PDFAnnotation(bounds: CGRect(origin: point, size: CGSize(width: 27, height: 30)),
                                       forType: .square, withProperties: nil)
            square.userName = "" // A synthetic markup control with a known empty author.
            square.contents = label
            page.addAnnotation(square)
        }
        viewer.scheduleAutoSave(annotationPage: pageIndex)
        switch saveMode {
        case 0: viewer.commitAnnotationsToDisk()
        case 1:
            let save = try XCTUnwrap(viewer.performAsyncSave(showFeedback: false))
            await save.value
        default: break // Check that closing alone flushes the pending edit.
        }
        if saveMode != 2 { XCTAssertFalse(state.hasUnsavedAnnotations, label) }
        XCTAssertTrue(manager.windowShouldClose(window), label)
        XCTAssertFalse(state.hasUnsavedAnnotations, label)
        XCTAssertNil(state.saveErrorMessage)
    }
}
