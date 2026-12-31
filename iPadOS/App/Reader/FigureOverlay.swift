import UIKit
import PDFKit

/// PDFKit owns scrolling, page tiling and pinch zoom. Hit testing passes through between figures.
final class FigureOverlay: UIView {
    private weak var reader: Reader?
    private weak var pdf: PDFView?
    private weak var page: PDFPage?
    private let index: Int
    private var source: Discovery?
    private var load: Task<Void, Never>?
    private var boxes: [FigureBox] = []

    init(reader: Reader, pdf: PDFView, page: PDFPage, index: Int) {
        self.reader = reader
        self.pdf = pdf
        self.page = page
        self.index = index
        super.init(frame: .zero)
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { nil }

    func configure(_ discovery: Discovery?) {
        guard source !== discovery else { return }
        load?.cancel()
        boxes.forEach { $0.removeFromSuperview() }
        boxes.removeAll()
        source = discovery
        guard let discovery, let reader, let page, page.document === reader.document else { return }
        load = Task { [weak self, weak reader, weak page, index] in
            let figures = await discovery.figures(on: index)
            guard !Task.isCancelled, let self, let reader, let page, page.document === reader.document,
                  reader.discovery === discovery, source === discovery else { return }
            // Small figures should remain reachable when a larger figure surrounds them.
            for figure in figures.sorted(by: { $0.bounds.area > $1.bounds.area }) {
                let box = FigureBox(reader: reader, source: discovery, figure: figure)
                boxes.append(box)
                addSubview(box)
            }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let page, let pdf, !bounds.isEmpty, isDescendant(of: pdf) else { return }
        for box in boxes {
            let rect = pdf.convert(box.figure.bounds, from: page)
            let local = convert(rect, from: pdf).intersection(bounds)
            box.frame = local.isNull ? .zero : local
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let reader, reader.canExtract, reader.discovering, reader.discovery === source,
              let page, let pdf, page.document === reader.document else { return false }
        let local = pdf.convert(convert(point, to: pdf), to: page)
        return boxes.contains { $0.figure.spot.contains(local, inFrame: $0.figure.bounds) }
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
}

private final class FigureBox: UIControl, UIDragInteractionDelegate {
    let figure: Figure
    private let source: Discovery
    private weak var reader: Reader?
    private var thumbnail: UIImage?

    init(reader: Reader, source: Discovery, figure: Figure) {
        self.reader = reader
        self.source = source
        self.figure = figure
        super.init(frame: .zero)
        layer.cornerRadius = 4
        layer.borderWidth = 1.5
        layer.borderColor = UIColor.systemBlue.cgColor
        backgroundColor = UIColor.systemBlue.withAlphaComponent(0.045)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = figure.name
        accessibilityHint = "Tap to preview, or hold and drag to another app."
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        let drag = UIDragInteraction(delegate: self)
        drag.isEnabled = true
        addInteraction(drag)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func tapped() {
        reader?.previewFigure(figure, from: source)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, thumbnail == nil else { return }
        Task { [weak self, source, figure] in
            if let image = await source.thumbnail(for: figure) {
                self?.thumbnail = UIImage(cgImage: image)
            }
        }
    }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
        guard let reader, reader.canExtract, reader.discovering, reader.discovery === source else { return [] }
        let item = UIDragItem(itemProvider: figure.provider())
        if let thumbnail {
            item.previewProvider = {
                let image = UIImageView(image: thumbnail)
                image.contentMode = .scaleAspectFit
                let scale = min(1, 210 / max(thumbnail.size.width, thumbnail.size.height))
                image.frame = CGRect(origin: .zero, size: CGSize(width: thumbnail.size.width * scale,
                                                                 height: thumbnail.size.height * scale))
                return UIDragPreview(view: image)
            }
        }
        return [item]
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: UIDragSession) -> Bool {
        false
    }
}
