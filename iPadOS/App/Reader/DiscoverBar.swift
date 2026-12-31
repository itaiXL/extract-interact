import SwiftUI

struct DiscoverBar: View {
    let reader: Reader
    let source: Discovery
    @State private var loadedPage: Int?
    @State private var figures: [Figure] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    reader.discovering.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Label("Discover", systemImage: "photo.on.rectangle.angled")
                            .font(.headline)
                        if reader.discovering, loadedPage == reader.page {
                            Text("\(figures.count)").monospacedDigit()
                        }
                        Image(systemName: reader.discovering ? "chevron.down" : "chevron.up")
                            .font(.caption.bold())
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityValue(reader.discovering ? "On" : "Off")
                Spacer(minLength: 4)
                if reader.discovering {
                    if loadedPage != reader.page {
                        ProgressView()
                    } else if figures.isEmpty {
                        Text("No figures found. Try Select Area.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("Hold and drag to another app")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            if reader.discovering, loadedPage == reader.page, !figures.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach(figures) { figure in
                            FigureTile(reader: reader, source: source, figure: figure)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .frame(height: 68)
                .padding(.bottom, 10)
            }
        }
        .background(.bar)
        .task(id: reader.discovering ? reader.page : -1) {
            guard reader.discovering else { return }
            let page = reader.page
            let items = await source.figures(on: page)
            guard !Task.isCancelled, reader.page == page, reader.discovery === source else { return }
            figures = items
            loadedPage = page
        }
    }
}

private struct FigureTile: View {
    let reader: Reader
    let source: Discovery
    let figure: Figure
    @State private var image: CGImage?

    var body: some View {
        Button { reader.previewFigure(figure, from: source) } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemGroupedBackground))
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().padding(4)
                } else { ProgressView() }
            }
            .frame(width: 104, height: 68)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.25)))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(figure.name)
        .accessibilityHint("Tap to preview or drag to another app.")
        .onDrag { figure.provider() }
        .task { image = await source.thumbnail(for: figure) }
    }
}
