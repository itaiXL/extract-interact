import SwiftUI
import PDFKit

struct PDFCanvas: UIViewRepresentable {
    let reader: Reader

    func makeUIView(context: Context) -> CanvasView {
        CanvasView(reader: reader)
    }

    func updateUIView(_ canvas: CanvasView, context: Context) {
        canvas.update(document: reader.document, selecting: reader.selecting, index: reader.page)
    }
}

final class CanvasView: UIView, @MainActor PDFPageOverlayViewProvider {
    private let pdf = PDFView()
    private let selection = SelectionLayer()
    private let reader: Reader
    private let visibleOverlays = NSHashTable<FigureOverlay>.weakObjects()

    init(reader: Reader) {
        self.reader = reader
        super.init(frame: .zero)
        pdf.pageOverlayViewProvider = self
        pdf.displayMode = .singlePageContinuous
        pdf.displayDirection = .vertical
        pdf.displayBox = .cropBox
        pdf.backgroundColor = .secondarySystemBackground
        pdf.pageBreakMargins = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        pdf.autoScales = true
        selection.pdf = pdf
        selection.reader = reader
        for child in [pdf, selection] {
            child.frame = bounds
            child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(child)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged),
                                               name: .PDFViewPageChanged, object: pdf)
    }

    required init?(coder: NSCoder) { nil }

    func update(document: PDFDocument?, selecting: Bool, index: Int) {
        reader.view = pdf
        if document !== pdf.document {
            pdf.document = document
            pdf.autoScales = true
            if index > 0, let target = document?.page(at: index) { pdf.go(to: target) }
        } else if let document, let current = pdf.currentPage,
                  document.index(for: current) != index, selection.isHidden,
                  window == nil, let target = document.page(at: index) {
            pdf.go(to: target)
        }
        let show = reader.discovering && !selecting && reader.discovery != nil
        if pdf.isInMarkupMode != show { pdf.isInMarkupMode = show }
        for overlay in visibleOverlays.allObjects {
            overlay.configure(show ? reader.discovery : nil)
        }
        selection.isHidden = !selecting
        if !selecting { selection.reset() }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        guard let document = view.document, document === reader.document else { return nil }
        let index = document.index(for: page)
        guard (0..<document.pageCount).contains(index) else { return nil }
        let overlay = FigureOverlay(reader: reader, pdf: view, page: page, index: index)
        visibleOverlays.add(overlay)
        overlay.configure(reader.discovering && !reader.selecting ? reader.discovery : nil)
        return overlay
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        reader.view = pdf
        if let document = pdf.document, document === reader.document,
           let target = document.page(at: reader.page), pdf.currentPage !== target {
            pdf.go(to: target)
        }
    }

    @objc private func pageChanged() {
        Task { @MainActor [weak self] in
            guard let self, self.window != nil else { return }
            reader.pageChanged(in: pdf)
        }
    }
}

/// The overlay intercepts touches only while selecting. Normal viewing remains entirely PDFKit.
private final class SelectionLayer: UIView {
    weak var reader: Reader?
    weak var pdf: PDFView?
    private var start: CGPoint?
    private var page: PDFPage?
    private var pageFrame = CGRect.zero
    private var box = CGRect.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { nil }

    func reset() {
        start = nil
        page = nil
        box = .zero
        setNeedsDisplay()
    }

    @objc private func drag(_ pan: UIPanGestureRecognizer) {
        guard let pdf, let reader, reader.selecting else { return }
        let point = pan.location(in: self)
        if pan.state == .began {
            let delta = pan.translation(in: self)
            let origin = CGPoint(x: point.x - delta.x, y: point.y - delta.y)
            guard let target = pdf.page(for: convert(origin, to: pdf), nearest: false) else { return }
            page = target
            start = origin
            pageFrame = convert(pdf.convert(target.bounds(for: .cropBox), from: target), from: pdf)
        }
        guard let page, let start else { return }
        guard pan.state == .began || pan.state == .changed || pan.state == .ended,
              pageFrame == convert(pdf.convert(page.bounds(for: .cropBox), from: page), from: pdf)
        else { reset(); return }
        box = CGRect(x: start.x, y: start.y, width: point.x - start.x, height: point.y - start.y)
            .standardized.intersection(pageFrame).intersection(bounds)
        setNeedsDisplay()
        if pan.state == .ended {
            defer { reset() }
            guard let document = pdf.document, document === reader.document else { return }
            do {
                let region = try Region.selection(box, in: pageFrame)
                reader.extract(document.index(for: page), region: region)
            } catch {
                reader.error = error.localizedDescription
            }
        }
    }

    override func draw(_ rect: CGRect) {
        guard !box.isEmpty else { return }
        let shade = UIBezierPath(rect: bounds)
        shade.append(UIBezierPath(rect: box))
        shade.usesEvenOddFillRule = true
        UIColor.black.withAlphaComponent(0.32).setFill()
        shade.fill()
        let border = UIBezierPath(rect: box)
        UIColor.white.setStroke()
        border.lineWidth = 4
        border.stroke()
        tintColor.setStroke()
        border.lineWidth = 2
        border.stroke()
    }
}
