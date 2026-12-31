import SwiftUI
import PDFKit

@MainActor @Observable
final class Reader {
    private(set) var document: PDFDocument?
    private(set) var title = "Extract & Interact"
    private(set) var thumbnails: Thumbnails?
    private(set) var page = 0
    private(set) var busy: String?
    private var bytes = Data()
    @ObservationIgnored weak var view: PDFView?
    private(set) var discovery: Discovery?
    var discovering = true
    var selecting = false
    var importing = false
    var showingAbout = false
    var preview: Extraction?
    var error: String?

    var count: Int { document?.pageCount ?? 0 }
    var ready: Bool { busy == nil && !importing && preview == nil && !selecting && !showingAbout && error == nil }
    var canRead: Bool { ready && document != nil }
    var canExtract: Bool { canRead && document?.allowsCopying == true }

    func openSample(_ sample: String = "Volcano") {
        guard let url = Bundle.main.url(forResource: sample, withExtension: "pdf") else {
            error = "The sample is missing. Open a PDF from Files."
            return
        }
        open(url, bundled: true)
    }

    func open(_ url: URL, bundled: Bool = false) {
        guard busy == nil else { return }
        busy = "Opening PDF…"
        Task {
            defer { busy = nil }
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    // Only the Files picker needs coordinated, security-scoped access.
                    if bundled { return try Data(contentsOf: url) }
                    return try PDFInput.read(url)
                }.value
                let pdf = try PDFInput.document(data)
                bytes = data
                page = 0
                document = pdf
                thumbnails = Thumbnails(data: data)
                discovery = pdf.allowsCopying ? Discovery(data) : nil
                discovering = true
                title = url.deletingPathExtension().lastPathComponent
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func pageChanged(in pdf: PDFView) {
        guard pdf === view, let document, pdf.document === document,
              let current = pdf.currentPage else { return }
        let index = document.index(for: current)
        if (0..<count).contains(index) { page = index }
    }

    func canStep(_ delta: Int) -> Bool { canRead && (0..<count).contains(page + delta) }
    func step(_ delta: Int) { go(to: page + delta) }

    func go(to index: Int) {
        guard canRead, (0..<count).contains(index), let target = document?.page(at: index) else { return }
        page = index
        view?.go(to: target)
    }

    func fitWidth() {
        guard let view, canRead else { return }
        view.autoScales = true
        view.scaleFactor = view.scaleFactorForSizeToFit
        view.autoScales = true
    }

    func previewFigure(_ figure: Figure, from source: Discovery) {
        guard canExtract, discovering, discovery === source else { return }
        busy = "Preparing figure…"
        Task {
            defer { busy = nil }
            do {
                preview = try await Task.detached(priority: .userInitiated) {
                    try figure.extract()
                }.value
            } catch { self.error = error.localizedDescription }
        }
    }

    func extractPage() { extract(page, region: .page) }

    func extract(_ index: Int, region: Region) {
        selecting = false
        guard canExtract else { return }
        busy = "Preparing preview…"
        let suffix = region.rect == Region.page.rect ? "page" : "selection"
        let name = String(title.prefix(80)) + " – \(suffix) \(index + 1)"
        Task {
            defer { busy = nil }
            do {
                preview = try await Task.detached(priority: .userInitiated) { [bytes] in
                    try Extraction.render(bytes, index: index, region: region, name: name)
                }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Serial access to a separate, lazy thumbnail document. No PDFKit instance crosses actors.
actor Thumbnails {
    private let data: Data
    private var document: PDFDocument?
    private let cache = NSCache<NSNumber, CGImage>()

    init(data: Data) {
        self.data = data
        cache.countLimit = 36
    }

    func image(at index: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = NSNumber(value: index)
        if let cached = cache.object(forKey: key) { return cached }
        if document == nil { document = try? PDFInput.document(data) }
        guard let document, index >= 0, index < document.pageCount,
              let page = document.page(at: index),
              let image = page.thumbnail(of: CGSize(width: 320, height: 380), for: .cropBox).cgImage
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
