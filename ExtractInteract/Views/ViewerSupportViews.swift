//
//  ViewerSupportViews.swift
//  ExtractInteract
//
//  Small supporting pieces of the document viewer: conditional shortcuts, thumbnail cells, scan ledger, vibrancy.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

// MARK: - Asynchronous Thumbnail Cell Loader
struct ThumbnailImageLoader: View {
    // Lazily recycled cells can outlive the window. Keep the identity needed for
    // invalidation without making every thumbnail an owner of the whole PDF.
    private let documentID: ObjectIdentifier
    private let docKey: String
    let page: PDFPage
    let index: Int
    /// Renders the thumbnail off the main thread from a private copy of the document.
    let background: PDFBackgroundDocument?
    @State private var image: NSImage?
    @State private var renderEpoch: Int = 0

    init(document: PDFDocument, page: PDFPage, index: Int, background: PDFBackgroundDocument?) {
        self.documentID = ObjectIdentifier(document)
        self.docKey = SlideThumbnailCache.key(for: document)
        self.page = page
        self.index = index
        self.background = background
    }

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                let box = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
                let aspect = box.height > 0 ? box.width / box.height : 1.33
                Rectangle()
                    .fill(Color.primary.opacity(0.04))
                    .aspectRatio(aspect, contentMode: .fit)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .task(id: "\(docKey)_\(index)_\(page.rotation)_\(renderEpoch)") { @MainActor in
            guard !Task.isCancelled, page.document.map(ObjectIdentifier.init) == documentID else { return }
            let hasLiveEdits = PDFImageLayerLivePageRegistry.shared.snapshot(for: page).cgPage != nil
            if hasLiveEdits {
                let liveThumb = renderLiveThumbnail(for: page)
                SlideThumbnailCache.shared.set(liveThumb, for: docKey, pageIndex: index)
                image = liveThumb
                return
            }
            if let cached = SlideThumbnailCache.shared.get(for: docKey, pageIndex: index) {
                image = cached
                return
            }
            guard let background = background else {
                let liveThumb = renderLiveThumbnail(for: page)
                SlideThumbnailCache.shared.set(liveThumb, for: docKey, pageIndex: index)
                image = liveThumb
                return
            }
            let pageIndex = index
            let epoch = renderEpoch
            let rotation = page.rotation
            let token = NativePDFPage.currentRenderToken(for: page)
            guard let rendered = await background.thumbnail(pageIndex: pageIndex, rotation: rotation), !Task.isCancelled,
                  epoch == renderEpoch, rotation == page.rotation,
                  page.document.map(ObjectIdentifier.init) == documentID,
                  token == NativePDFPage.currentRenderToken(for: page) else { return }
            let thumbnail = NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
            SlideThumbnailCache.shared.set(thumbnail, for: docKey, pageIndex: pageIndex)
            image = thumbnail
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFPageThumbnailDidInvalidate)) { notif in
            guard let targetKey = notif.userInfo?["docKey"] as? String,
                  targetKey.isEmpty || targetKey == docKey,
                  let targetPage = notif.userInfo?["pageIndex"] as? Int,
                  targetPage == -1 || targetPage == index else { return }
            renderEpoch &+= 1
            if targetPage == -1 {
                image = nil
            } else {
                // Render fresh thumbnail directly from the live on-screen NativePDFPage so edits appear in the sidebar immediately.
                let liveThumb = renderLiveThumbnail(for: page)
                SlideThumbnailCache.shared.set(liveThumb, for: docKey, pageIndex: index)
                image = liveThumb
            }
        }
    }

    private func renderLiveThumbnail(for page: PDFPage) -> NSImage {
        let displayBounds = page.bounds(for: .mediaBox).applying(page.transform(for: .mediaBox)).standardized
        let maxDimension: CGFloat = 440.0
        let aspect = displayBounds.width / max(1, displayBounds.height)
        let targetSize = aspect > 1.0
            ? NSSize(width: maxDimension, height: max(10, maxDimension / aspect))
            : NSSize(width: max(10, maxDimension * aspect), height: maxDimension)
        return NativeFreeTextAnnotation.withOffscreenRendering {
            page.thumbnail(of: targetSize, for: .mediaBox)
        }
    }
}

/// Remembers which pages have been scanned for figures and text. Deliberately not observable.
final class HotspotScanLedger {
    var imagePages: Set<Int> = []
    var textPages: Set<Int> = []
    /// True while a Notes-sidebar refresh is queued for the next pass of the run loop.
}

/// Bookkeeping for saving the open file: how it looked on disk when last read or written, whether a
/// write is running in the background, and how many edits there have been. Deliberately not observable.
nonisolated final class ViewerSaveLedger: @unchecked Sendable {
    private let lock = NSLock()
    /// The file as this viewer last read or wrote it. A different state at save time means another app changed it.
    var knownStamp: PDFDocumentSaver.DiskStamp?
    /// A synchronous save can take over before the background completion reaches the main actor.
    private(set) var inFlightID: UUID?
    var inFlight: Bool { inFlightID != nil }
    /// Updated under the destination's swap lock before a synchronous save can reserve it.
    private var inFlightSwapState: (urlPath: String, swappedStamp: PDFDocumentSaver.DiskStamp?)?
    /// Counts edits; a save that started at an older count leaves the document marked as changed.
    var editGeneration = 0
    /// True while the user is being asked what to do about a file that changed on disk.
    var conflictPending = false
    /// When a manual `⌘S` or follow-up save arrives while a write is in flight, run it once that write finishes.
    var pendingSaveFeedback: Bool? = nil

    @discardableResult
    func recordInFlightStart(for url: URL) -> UUID {
        let id = UUID()
        lock.withLock {
            inFlightID = id
            inFlightSwapState = (url.standardizedFileURL.path, nil)
        }
        return id
    }

    func recordInFlightSwapped(for url: URL, stamp: PDFDocumentSaver.DiskStamp?) {
        let path = url.standardizedFileURL.path
        lock.lock()
        if let state = inFlightSwapState, state.urlPath == path {
            inFlightSwapState = (path, stamp)
        }
        lock.unlock()
    }

    func clearInFlight() {
        lock.lock()
        inFlightID = nil
        inFlightSwapState = nil
        lock.unlock()
    }

    /// Returns the most up-to-date stamp produced by this viewer's own background save if one
    /// already swapped onto `url` while `@MainActor` hasn't resumed yet, preventing false
    /// `SaveError.changedOnDisk` conflicts against our own write.
    func effectiveKnownStamp(for url: URL) -> PDFDocumentSaver.DiskStamp? {
        let path = url.standardizedFileURL.path
        lock.lock()
        let swapped = (inFlightSwapState?.urlPath == path) ? inFlightSwapState?.swappedStamp : nil
        let baseline = knownStamp
        lock.unlock()
        return swapped ?? baseline
    }
}

// MARK: - Native macOS Visual Effect Vibrancy Material
struct NativeVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

// MARK: - Sidebar split

/// Lays out the sidebar and the page area: in a native split view with a draggable divider, or in a
/// plain row for the viewer embedded in PDF Studio.
struct ViewerSplitContainer<Content: View>: View {
    let usesNativeSplit: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        if usesNativeSplit {
            HSplitView(content: content)
        } else {
            HStack(spacing: 0, content: content)
        }
    }
}
