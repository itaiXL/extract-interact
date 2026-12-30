#if DEBUG
import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import PDFKit
import ScreenCaptureKit

// MARK: - Non-Intrusive Debug Automation & Video Verification Harness

/// Drives a real `ExtractInteract` viewer window strictly in-process without stealing OS focus,
/// moving the user's real mouse cursor, or touching `NSPasteboard.general`, while recording a
/// hardware-encoded 10–20s MP4 video + PNG keyframes + JSON telemetry of only that window.
@MainActor
public final class DebugAutomationHarness {
    public static let shared = DebugAutomationHarness()

    /// True while automated UI/video scenarios are running; disables `NSApp.activate` and Welcome windows.
    public nonisolated(unsafe) static var isAutomationMode: Bool = false

    /// Synthetic pointer position in window coordinates when driving non-intrusive tests.
    public private(set) var syntheticWindowPoint: NSPoint? = nil

    public static func effectiveMouseLocation(in window: NSWindow) -> NSPoint {
        if isAutomationMode, let pt = shared.syntheticWindowPoint {
            return pt
        }
        return window.mouseLocationOutsideOfEventStream
    }

    // MARK: - Telemetry & Scenario Output

    public struct ScenarioTelemetry: Codable {
        public let scenarioName: String
        public let durationSeconds: Double
        public let frameCount: Int
        public let captureBackend: String
        public let videoPath: String?
        public let keyframePaths: [String]
        public let checkpoints: [Checkpoint]
    }

    public struct Checkpoint: Codable {
        public let label: String
        public let timestamp: Double
        public let pageIndex: Int
        public let isEditMode: Bool
        public let hoveredHotspotID: String?
        public let selectedImageItemID: String?
        public let selectedImageRect: CGRect?
        public let hasInlineEditor: Bool
        public let inlineEditorText: String?
        public let inlineEditorFrame: CGRect?
        public let scrollOrigin: CGPoint?
        public let scaleFactor: CGFloat
        public let isSmartFit: Bool
        public let searchHighlightCount: Int
        public let activeSelectionBounds: CGRect?
        public let notes: [String]
    }

    // MARK: - HUD Overlay (Synthetic Cursor + Click Ripples + Live State Strip)

    private final class AutomationHUD {
        var isHidden = false
        var cursorPoint: NSPoint? = nil
        var clickRipplePoint: NSPoint? = nil
        var clickRippleColor: NSColor = .systemTeal
        var clickRippleAge: CGFloat = 1.0
        var keyBadgeText: String? = nil
        var statusLine: String = "AUTO"

        // Avoid attributed-string measurement during nested offscreen AppKit
        // drawing. These short diagnostic labels contain plain BMP characters.
        private struct Badge {
            let font: CTFont
            let glyphs: [CGGlyph]
            let width: CGFloat
            let advance: CGFloat

            init(_ label: String, size: CGFloat) {
                let face = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
                let chars = Array(label.utf16)
                var glyphs = [CGGlyph](repeating: 0, count: chars.count)
                CTFontGetGlyphsForCharacters(face, chars, &glyphs, chars.count)
                self.font = face
                self.glyphs = glyphs
                self.width = CGFloat(CTFontGetAdvancesForGlyphs(face, .horizontal, glyphs, nil, glyphs.count))
                self.advance = width / CGFloat(max(1, glyphs.count))
            }

            func draw(x: CGFloat, y: CGFloat) {
                guard !glyphs.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
                let points = glyphs.indices.map { CGPoint(x: x + CGFloat($0) * advance, y: y) }
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.setFillColor(gray: 1, alpha: 1)
                CTFontDrawGlyphs(font, glyphs, points, glyphs.count, ctx)
                ctx.restoreGState()
            }
        }

        func draw(in bounds: NSRect) {
            // Compact top-right state telemetry strip
            let status = Badge(statusLine, size: 11)
            let pillRect = NSRect(
                x: bounds.maxX - status.width - 26,
                y: bounds.maxY - 34,
                width: status.width + 16,
                height: 22
            )
            NSColor.black.withAlphaComponent(0.76).setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6).fill()
            NSColor.systemTeal.withAlphaComponent(0.8).setStroke()
            let stroke = NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6)
            stroke.lineWidth = 1.0
            stroke.stroke()
            status.draw(x: pillRect.minX + 8, y: pillRect.minY + 7)

            // Keystroke badge near bottom-left
            if let keyBadge = keyBadgeText, !keyBadge.isEmpty {
                let badge = Badge(keyBadge, size: 13)
                let kRect = NSRect(x: 16, y: 16, width: badge.width + 18, height: 26)
                NSColor.systemIndigo.withAlphaComponent(0.88).setFill()
                NSBezierPath(roundedRect: kRect, xRadius: 7, yRadius: 7).fill()
                badge.draw(x: kRect.minX + 9, y: kRect.minY + 8)
            }

            // Click ripple
            if let ripplePt = clickRipplePoint, clickRippleAge < 1.0 {
                let radius = 8.0 + 22.0 * clickRippleAge
                let alpha = max(0, 1.0 - clickRippleAge)
                let rRect = NSRect(
                    x: ripplePt.x - radius,
                    y: ripplePt.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                clickRippleColor.withAlphaComponent(0.35 * alpha).setFill()
                NSBezierPath(ovalIn: rRect).fill()
                clickRippleColor.withAlphaComponent(0.95 * alpha).setStroke()
                let ring = NSBezierPath(ovalIn: rRect)
                ring.lineWidth = 2.0
                ring.stroke()
            }

            // Synthetic cursor arrow
            if let pt = cursorPoint {
                let arrow = NSBezierPath()
                arrow.move(to: pt)
                arrow.line(to: NSPoint(x: pt.x + 14, y: pt.y - 10))
                arrow.line(to: NSPoint(x: pt.x + 7, y: pt.y - 11))
                arrow.line(to: NSPoint(x: pt.x + 10, y: pt.y - 19))
                arrow.line(to: NSPoint(x: pt.x + 6, y: pt.y - 20))
                arrow.line(to: NSPoint(x: pt.x + 3, y: pt.y - 12))
                arrow.line(to: NSPoint(x: pt.x, y: pt.y - 16))
                arrow.close()
                NSColor.black.setFill()
                arrow.fill()
                NSColor.white.setStroke()
                arrow.lineWidth = 1.5
                arrow.stroke()
            }
        }
    }

    // MARK: - Window Session & Recorder

    public final class WindowDriver {
        public let window: NSWindow
        public let scenarioName: String
        public let outputDirectory: URL
        public let privatePasteboard: NSPasteboard
        private let previousPasteboardOverride: NSPasteboard?
        private let hudView: AutomationHUD
        private var eventNumberCounter: Int = 1000

        // Recording state
        private var writer: AVAssetWriter?
        private var input: AVAssetWriterInput?
        private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        private var videoURL: URL?
        private var recordingStartTime: Date?
        private var capturedFrameCount: Int = 0
        private var keyframePaths: [String] = []
        private var checkpoints: [Checkpoint] = []
        private var frameSize: CGSize = .zero
        private var captureBackendName: String = "BackingStore"
        private var scWindow: SCWindow?
        private var scConfig: SCStreamConfiguration?
        private var captureTimer: Timer?
        private var isRecording = false

        init(
            window: NSWindow,
            scenarioName: String,
            outputDirectory: URL,
            privatePasteboard: NSPasteboard,
            previousPasteboardOverride: NSPasteboard?
        ) {
            self.window = window
            self.scenarioName = scenarioName
            self.outputDirectory = outputDirectory
            self.privatePasteboard = privatePasteboard
            self.previousPasteboardOverride = previousPasteboardOverride

            // Keep the synthetic cursor and status out of both the AppKit
            // theme frame and SwiftUI's managed view hierarchy.
            let hud = AutomationHUD()
            self.hudView = hud
        }

        public var pdfView: CustomPDFView? {
            findView(ofType: CustomPDFView.self, in: window.contentView)
        }

        public var overlayView: PDFOverlayView? {
            pdfView?.overlayView ?? findView(ofType: PDFOverlayView.self, in: window.contentView)
        }

        public var scrollView: NSScrollView? {
            pdfView?.findScrollView()
        }

        private func findView<T: NSView>(ofType type: T.Type, in root: NSView?) -> T? {
            guard let root else { return nil }
            if let match = root as? T { return match }
            for sub in root.subviews {
                if let found = findView(ofType: type, in: sub) { return found }
            }
            return nil
        }

        private func findAllViews<T: NSView>(ofType type: T.Type, in root: NSView?) -> [T] {
            guard let root else { return [] }
            var out: [T] = []
            if let match = root as? T { out.append(match) }
            for sub in root.subviews {
                out.append(contentsOf: findAllViews(ofType: type, in: sub))
            }
            return out
        }

        // Initializing the video encoder can perform synchronous system work.
        // Transfer the freshly opened writer once, then feed it on the main actor.
        @concurrent
        private static func startVideo(at outMP4: URL, width evenW: Int, height evenH: Int) async throws
            -> sending (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor) {
            let assetWriter = try AVAssetWriter(outputURL: outMP4, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: evenW,
                AVVideoHeightKey: evenH,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 3_500_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            writerInput.expectsMediaDataInRealTime = true
            let pbAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: evenW,
                kCVPixelBufferHeightKey as String: evenH
            ]
            let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: writerInput,
                sourcePixelBufferAttributes: pbAttrs
            )
            assetWriter.add(writerInput)
            assetWriter.startWriting()
            assetWriter.startSession(atSourceTime: .zero)
            return (assetWriter, writerInput, pixelAdaptor)
        }

        public func startRecording(fps: Int = 10) async throws {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            let outMP4 = outputDirectory.appendingPathComponent("\(scenarioName).mp4")
            try? FileManager.default.removeItem(at: outMP4)
            self.videoURL = outMP4

            guard let frameView = window.contentView?.superview ?? window.contentView else { throw CocoaError(.fileWriteUnknown) }
            let rawW = max(320, Int(frameView.bounds.width))
            let rawH = max(240, Int(frameView.bounds.height))
            // H.264 requires even dimensions
            let evenW = rawW - (rawW % 2)
            let evenH = rawH - (rawH % 2)
            self.frameSize = CGSize(width: evenW, height: evenH)

            let (assetWriter, writerInput, pixelAdaptor) = try await Self.startVideo(
                at: outMP4, width: evenW, height: evenH)
            self.writer = assetWriter
            self.input = writerInput
            self.adaptor = pixelAdaptor
            self.recordingStartTime = Date()
            self.capturedFrameCount = 0
            self.isRecording = true

            // Use ScreenCaptureKit ONLY if Screen Recording TCC permission is already granted (zero TCC prompt).
            let hasScreenAccess = await Task.detached(priority: .utility) {
                CGPreflightScreenCaptureAccess()
            }.value
            if hasScreenAccess {
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                   let match = content.windows.first(where: { Int($0.windowID) == window.windowNumber }) {
                    self.scWindow = match
                    let cfg = SCStreamConfiguration()
                    cfg.width = evenW
                    cfg.height = evenH
                    cfg.scalesToFit = true
                    cfg.showsCursor = false
                    self.scConfig = cfg
                    self.captureBackendName = "ScreenCaptureKit"
                }
            }

            if self.captureBackendName == "ScreenCaptureKit" {
                let interval = 1.0 / Double(max(5, fps))
                let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.captureCurrentFrame()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.captureTimer = timer
            }
            await captureCurrentFrame()
        }

        private func updateHUDStatus() {
            let pv = pdfView
            let ov = overlayView
            let pageNum = (pv?.currentPage.flatMap { pv?.document?.index(for: $0) } ?? 0) + 1
            let total = pv?.document?.pageCount ?? 0
            let mode = (pv?.isImageEditModeActive == true) ? "EDIT" : "READ"
            let selImg = ov?.selectedImageItemID != nil ? "IMG" : (ov?.inlineTextView != nil ? "TXT" : "-")
            let hover = pv?.hoveredHotspot != nil ? "HOV" : "-"
            hudView.statusLine = "P\(pageNum)/\(total) | \(mode) | SEL:\(selImg) | \(hover) | F\(capturedFrameCount)"
            if hudView.clickRippleAge < 1.0 {
                hudView.clickRippleAge = min(1.0, hudView.clickRippleAge + 0.16)
            }
        }

        private func addingHUD(to image: CGImage) -> CGImage {
            let size = window.frame.size
            guard !hudView.isHidden, size.width > 0, size.height > 0,
                  let ctx = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
            let bounds = CGRect(origin: .zero, size: size)
            ctx.scaleBy(x: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
            ctx.draw(image, in: bounds)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            hudView.draw(in: bounds)
            return ctx.makeImage() ?? image
        }

        private func grabWindowCGImage() async -> CGImage? {
            updateHUDStatus()
            if let scWindow, let scConfig {
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: scConfig) {
                    return addingHUD(to: img)
                }
            }
            // Non-TCC fallback: render window backing view + overlay CALayers
            guard let frameView = window.contentView?.superview ?? window.contentView else { return nil }
            let bounds = frameView.bounds
            guard bounds.width > 10, bounds.height > 10,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else {
                return nil
            }
            frameView.cacheDisplay(in: bounds, to: rep)
            return rep.cgImage.map { addingHUD(to: $0) }
        }

        public func captureCurrentFrame() async {
            guard isRecording,
                  let writer,
                  writer.status == .writing,
                  let input,
                  input.isReadyForMoreMediaData,
                  let adaptor,
                  let cgImage = await grabWindowCGImage() else {
                return
            }

            let elapsed = max(0, Date().timeIntervalSince(recordingStartTime ?? Date()))
            let pts = CMTime(seconds: elapsed, preferredTimescale: 600)

            var pixelBufferOut: CVPixelBuffer?
            let pool = adaptor.pixelBufferPool
            let status: CVReturn
            if let pool {
                status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBufferOut)
            } else {
                let attrs: [String: Any] = [
                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
                ]
                status = CVPixelBufferCreate(
                    nil, Int(frameSize.width), Int(frameSize.height),
                    kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBufferOut
                )
            }
            guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else { return }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: baseAddress,
                width: Int(frameSize.width),
                height: Int(frameSize.height),
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            ctx.interpolationQuality = .high
            ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
            ctx.fill(CGRect(origin: .zero, size: frameSize))
            ctx.draw(cgImage, in: CGRect(origin: .zero, size: frameSize))

            if adaptor.append(pixelBuffer, withPresentationTime: pts) {
                capturedFrameCount += 1
            }
        }

        // MARK: - Window & Canvas Event Helpers (Never Moves OS Cursor)

        private func pumpMainRunLoopOnce() {
            while let ev = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
                NSApp.sendEvent(ev)
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        public func stepRunLoop(for seconds: TimeInterval) async {
            let deadline = Date().addingTimeInterval(seconds)
            let frameSpacing: TimeInterval = 0.14
            var nextCapture = Date()
            while Date() < deadline {
                pumpMainRunLoopOnce()
                if captureBackendName != "ScreenCaptureKit", Date() >= nextCapture {
                    await captureCurrentFrame()
                    nextCapture = Date().addingTimeInterval(frameSpacing)
                }
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            await captureCurrentFrame()
        }

        public func windowPoint(forNormalizedPagePoint normPt: CGPoint, pageIndex: Int = 0) -> NSPoint? {
            guard let pv = pdfView,
                  let doc = pv.document,
                  let page = doc.page(at: pageIndex),
                  let ov = overlayView else { return nil }
            let bounds = page.bounds(for: pv.displayBox)
            let pagePt = CGPoint(
                x: bounds.minX + normPt.x * bounds.width,
                y: bounds.minY + (1.0 - normPt.y) * bounds.height
            )
            let viewPt = pv.convert(pagePt, from: page)
            let ovPt = ov.convert(viewPt, from: pv)
            return ov.convert(ovPt, to: nil)
        }

        public func windowPoint(forPagePoint pagePt: CGPoint, pageIndex: Int = 0) -> NSPoint? {
            guard let pv = pdfView,
                  let doc = pv.document,
                  let page = doc.page(at: pageIndex),
                  let ov = overlayView else { return nil }
            let viewPt = pv.convert(pagePt, from: page)
            let ovPt = ov.convert(viewPt, from: pv)
            return ov.convert(ovPt, to: nil)
        }

        private func makeMouseEvent(
            _ type: NSEvent.EventType,
            windowPoint: NSPoint,
            modifiers: NSEvent.ModifierFlags = [],
            clickCount: Int = 1
        ) -> NSEvent? {
            eventNumberCounter += 1
            return NSEvent.mouseEvent(
                with: type,
                location: windowPoint,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: eventNumberCounter,
                clickCount: clickCount,
                pressure: (type == .leftMouseUp || type == .rightMouseUp || type == .mouseMoved) ? 0.0 : 1.0
            )
        }

        public func moveMouse(to windowPoint: NSPoint, duration: TimeInterval = 0.25) async {
            let start = hudView.cursorPoint ?? windowPoint
            let steps = max(2, Int(duration / 0.03))
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let pt = NSPoint(
                    x: start.x + (windowPoint.x - start.x) * t,
                    y: start.y + (windowPoint.y - start.y) * t
                )
                DebugAutomationHarness.shared.syntheticWindowPoint = pt
                hudView.cursorPoint = pt
                if let ev = makeMouseEvent(.mouseMoved, windowPoint: pt) {
                    if let ov = overlayView {
                        ov.mouseMoved(with: ev)
                    } else {
                        window.sendEvent(ev)
                    }
                }
                await stepRunLoop(for: duration / Double(steps))
            }
        }

        public func click(at windowPoint: NSPoint, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) async {
            await moveMouse(to: windowPoint, duration: 0.14)
            hudView.clickRipplePoint = windowPoint
            hudView.clickRippleColor = clickCount >= 2 ? .systemOrange : .systemTeal
            hudView.clickRippleAge = 0.0
            let shouldRouteDirectlyToPDFView: Bool = {
                guard !window.isKeyWindow, let pv = pdfView else { return false }
                let ptInPDF = pv.convert(windowPoint, from: nil)
                guard pv.bounds.contains(ptInPDF) else { return false }
                return overlayView?.hitTest(ptInPDF) == nil
            }()
            for c in 1...clickCount {
                if let down = makeMouseEvent(.leftMouseDown, windowPoint: windowPoint, modifiers: modifiers, clickCount: c) {
                    if shouldRouteDirectlyToPDFView, let pv = pdfView {
                        pv.mouseDown(with: down)
                    } else {
                        window.sendEvent(down)
                    }
                }
                await stepRunLoop(for: 0.04)
                if let up = makeMouseEvent(.leftMouseUp, windowPoint: windowPoint, modifiers: modifiers, clickCount: c) {
                    if shouldRouteDirectlyToPDFView, let pv = pdfView {
                        pv.mouseUp(with: up)
                    } else {
                        window.sendEvent(up)
                    }
                }
                await stepRunLoop(for: 0.05)
            }
            await stepRunLoop(for: 0.12)
        }

        public func drag(from start: NSPoint, to end: NSPoint, duration: TimeInterval = 0.45,
                         modifiers: NSEvent.ModifierFlags = [],
                         observe: (_ event: NSEvent, _ returned: Bool) -> Void = { _, _ in }) async {
            func deliverDrag(_ event: NSEvent) {
                observe(event, false)
                window.sendEvent(event)
                observe(event, true)
            }
            await moveMouse(to: start, duration: 0.14)
            hudView.clickRipplePoint = start
            hudView.clickRippleColor = .systemBlue
            hudView.clickRippleAge = 0.0
            if let down = makeMouseEvent(.leftMouseDown, windowPoint: start, modifiers: modifiers) {
                deliverDrag(down)
            }
            let steps = max(6, Int(duration / 0.03))
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let pt = NSPoint(
                    x: start.x + (end.x - start.x) * t,
                    y: start.y + (end.y - start.y) * t
                )
                DebugAutomationHarness.shared.syntheticWindowPoint = pt
                hudView.cursorPoint = pt
                if let dragEv = makeMouseEvent(.leftMouseDragged, windowPoint: pt, modifiers: modifiers) {
                    deliverDrag(dragEv)
                }
                await stepRunLoop(for: duration / Double(steps))
            }
            if let up = makeMouseEvent(.leftMouseUp, windowPoint: end, modifiers: modifiers) {
                deliverDrag(up)
            }
            await stepRunLoop(for: 0.18)
        }

        public func pressKey(
            _ characters: String,
            keyCode: UInt16,
            modifiers: NSEvent.ModifierFlags = [],
            badge: String? = nil
        ) async {
            hudView.keyBadgeText = badge ?? characters
            if let down = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters.lowercased(),
                isARepeat: false,
                keyCode: keyCode
            ) {
                if !window.isKeyWindow, modifiers.contains(.command) {
                    if !window.performKeyEquivalent(with: down) {
                        NSApp.postEvent(down, atStart: false)
                    }
                } else {
                    // Posting to NSApp queue exercises NSEvent.addLocalMonitorForEvents (`keyMonitor`) as well as NSResponder!
                    NSApp.postEvent(down, atStart: false)
                }
            }
            await stepRunLoop(for: 0.08)
            if let up = NSEvent.keyEvent(
                with: .keyUp,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters.lowercased(),
                isARepeat: false,
                keyCode: keyCode
            ) {
                NSApp.postEvent(up, atStart: false)
            }
            await stepRunLoop(for: 0.16)
            hudView.keyBadgeText = nil
        }

        public func typeText(_ text: String) async {
            hudView.keyBadgeText = "Type: \(text)"
            for ch in text {
                let str = String(ch)
                let keyCode: UInt16 = (ch == "\n" || ch == "\r") ? 36 : 0
                if let tv = window.firstResponder as? NSTextView {
                    tv.insertText(str, replacementRange: tv.selectedRange())
                } else if let down = NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: str,
                    charactersIgnoringModifiers: str,
                    isARepeat: false,
                    keyCode: keyCode
                ) {
                    NSApp.postEvent(down, atStart: false)
                }
                await stepRunLoop(for: 0.04)
            }
            await stepRunLoop(for: 0.15)
            hudView.keyBadgeText = nil
        }

        public func scrollWheel(deltaY: CGFloat, at windowPoint: NSPoint, steps: Int = 8) async {
            await moveMouse(to: windowPoint, duration: 0.1)
            let perStep = deltaY / CGFloat(max(1, steps))
            for _ in 0..<steps {
                if let cgEv = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 1,
                    wheel1: Int32(perStep),
                    wheel2: 0,
                    wheel3: 0
                ), let nsEv = NSEvent(cgEvent: cgEv) {
                    if let sv = scrollView {
                        sv.scrollWheel(with: nsEv)
                    } else {
                        window.sendEvent(nsEv)
                    }
                }
                await stepRunLoop(for: 0.04)
            }
            await stepRunLoop(for: 0.15)
        }

        @discardableResult
        public func clickButton(matching text: String) async -> Bool {
            let lower = text.lowercased()
            let buttons = findAllViews(ofType: NSButton.self, in: window.contentView?.superview)
            for btn in buttons where !btn.isHidden && btn.isEnabled {
                let hay = [btn.title, btn.toolTip ?? "", btn.accessibilityLabel() ?? "", btn.accessibilityTitle() ?? ""]
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(lower) {
                    let center = btn.convert(NSPoint(x: btn.bounds.midX, y: btn.bounds.midY), to: nil)
                    await moveMouse(to: center, duration: 0.16)
                    hudView.clickRipplePoint = center
                    hudView.clickRippleColor = .systemGreen
                    hudView.clickRippleAge = 0.0
                    btn.performClick(nil)
                    await stepRunLoop(for: 0.2)
                    return true
                }
            }
            return false
        }

        public func setSearchQuery(_ query: String) async {
            await pressKey("f", keyCode: 3, modifiers: .command, badge: "⌘F")
            let fields = findAllViews(ofType: NSTextField.self, in: window.contentView)
            for field in fields where !field.isHidden && field.isEditable {
                let placeholder = (field.placeholderString ?? "").lowercased()
                if placeholder.contains("search") || placeholder.contains("find") {
                    field.stringValue = query
                    NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
                    if let action = field.action {
                        NSApp.sendAction(action, to: field.target, from: field)
                    }
                    await stepRunLoop(for: 0.35)
                    return
                }
            }
        }

        // MARK: - Checkpoints & Finishing

        public func recordCheckpoint(_ label: String, notes: [String] = []) async -> Checkpoint {
            let pv = pdfView
            let ov = overlayView
            let sv = scrollView
            let pageIdx = pv?.currentPage.flatMap { pv?.document?.index(for: $0) } ?? 0
            let selRect: CGRect? = ov?.selectedImageItemID.flatMap { id in
                guard let doc = pv?.document,
                      let page = ov?.selectedImagePage ?? pv?.currentPage,
                      let store = PDFImageLayerStore.store(for: doc),
                      let item = store.item(id: id, onPage: doc.index(for: page)) else { return nil }
                return item.rect
            }
            let cp = Checkpoint(
                label: label,
                timestamp: Date().timeIntervalSince(recordingStartTime ?? Date()),
                pageIndex: pageIdx,
                isEditMode: pv?.isImageEditModeActive ?? false,
                hoveredHotspotID: pv?.hoveredHotspot?.id.uuidString,
                selectedImageItemID: ov?.selectedImageItemID?.uuidString,
                selectedImageRect: selRect,
                hasInlineEditor: ov?.inlineTextView != nil,
                inlineEditorText: ov?.inlineTextView?.string,
                inlineEditorFrame: ov?.inlineTextView?.frame,
                scrollOrigin: sv?.contentView.bounds.origin,
                scaleFactor: pv?.scaleFactor ?? 1.0,
                isSmartFit: pv?.isSmartFitActive ?? false,
                searchHighlightCount: pv?.highlightedSelections?.count ?? 0,
                activeSelectionBounds: pv?.currentSelection.flatMap { sel in
                    sel.pages.first.map { sel.bounds(for: $0) }
                },
                notes: notes
            )
            checkpoints.append(cp)

            if let cg = await grabWindowCGImage() {
                let keyURL = outputDirectory.appendingPathComponent("\(scenarioName)-\(String(format: "%02d", keyframePaths.count + 1))-\(label).png")
                let rep = NSBitmapImageRep(cgImage: cg)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: keyURL)
                    keyframePaths.append(keyURL.path)
                }
            }
            return cp
        }

        public func finish() async -> ScenarioTelemetry {
            isRecording = false
            captureTimer?.invalidate()
            captureTimer = nil

            await captureCurrentFrame()

            if let writer, let input {
                input.markAsFinished()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    writer.finishWriting {
                        cont.resume()
                    }
                }
            }

            NativePDFExtractor.debugPasteboardOverride = previousPasteboardOverride

            let duration = Date().timeIntervalSince(recordingStartTime ?? Date())
            let telemetry = ScenarioTelemetry(
                scenarioName: scenarioName,
                durationSeconds: duration,
                frameCount: capturedFrameCount,
                captureBackend: captureBackendName,
                videoPath: videoURL?.path,
                keyframePaths: keyframePaths,
                checkpoints: checkpoints
            )
            let jsonURL = outputDirectory.appendingPathComponent("\(scenarioName)-telemetry.json")
            if let data = try? JSONEncoder().encode(telemetry) {
                try? data.write(to: jsonURL)
            }
            return telemetry
        }
    }

    /// Opens a background, non-activating viewer window with isolated clipboard & synthetic HUD.
    public func beginWindowScenario(
        name: String,
        pdfURL: URL,
        outputDirectory: URL,
        windowSize: NSSize = NSSize(width: 1280, height: 820)
    ) async throws -> WindowDriver {
        Self.isAutomationMode = true
        let pb = NSPasteboard(name: NSPasteboard.Name("ExtractInteractDebugPB-\(UUID().uuidString)"))
        let prevPB = NativePDFExtractor.debugPasteboardOverride
        NativePDFExtractor.debugPasteboardOverride = pb

        let window = PDFDocumentWindowManager.shared.makeViewerWindow(for: pdfURL)
        window.setFrame(NSRect(x: 40, y: 40, width: windowSize.width, height: windowSize.height), display: false)
        window.orderBack(nil)

        let driver = WindowDriver(
            window: window,
            scenarioName: name,
            outputDirectory: outputDirectory,
            privatePasteboard: pb,
            previousPasteboardOverride: prevPB
        )
        await driver.stepRunLoop(for: 0.7)
        try await driver.startRecording()
        return driver
    }

    // MARK: - Optional CLI Entry Point (`--ui-test-scenario <json> --output-dir <dir>`)

    public func runCLIIfRequested(arguments: [String]) -> Bool {
        guard let idx = arguments.firstIndex(of: "--ui-test-scenario"),
              idx + 1 < arguments.count else {
            return false
        }
        let scenarioPath = arguments[idx + 1]
        let outDir: URL
        if let oIdx = arguments.firstIndex(of: "--output-dir"), oIdx + 1 < arguments.count {
            outDir = URL(fileURLWithPath: arguments[oIdx + 1], isDirectory: true)
        } else {
            outDir = FileManager.default.temporaryDirectory.appendingPathComponent("ExtractInteractVisualRun", isDirectory: true)
        }
        Self.isAutomationMode = true
        NSApp.setActivationPolicy(.accessory)

        Task { @MainActor in
            let pdfURL = URL(fileURLWithPath: scenarioPath)
            if FileManager.default.fileExists(atPath: pdfURL.path) {
                if let driver = try? await beginWindowScenario(name: pdfURL.deletingPathExtension().lastPathComponent, pdfURL: pdfURL, outputDirectory: outDir) {
                    await driver.stepRunLoop(for: 2.0)
                    _ = await driver.recordCheckpoint("cli-opened")
                    _ = await driver.finish()
                    driver.window.close()
                }
            }
            NSApp.terminate(nil)
        }
        return true
    }
}
#endif
