import SwiftUI
import UniformTypeIdentifiers
import PDFKit

struct ReaderView: View {
    @Environment(\.horizontalSizeClass) private var width
    @State private var reader = Reader()
    @State private var compact: NavigationSplitViewColumn = .detail
    @State private var visibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        @Bindable var reader = reader
        NavigationSplitView(columnVisibility: $visibility, preferredCompactColumn: $compact) {
            PagesSidebar(reader: reader) { index in
                reader.go(to: index)
                compact = .detail
            }
            .navigationTitle("Pages")
            .navigationSplitViewColumnWidth(min: 160, ideal: 210, max: 300)
            .toolbar {
                if width == .compact {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Open PDF", systemImage: "folder") { reader.importing = true }
                            .disabled(!reader.ready)
                    }
                }
            }
        } detail: {
            ZStack {
                if reader.document != nil {
                    PDFCanvas(reader: reader)
                        .disabled(reader.busy != nil)
                } else if reader.busy == nil {
                    ContentUnavailableView {
                        Label("Extract & Interact", systemImage: "doc.viewfinder")
                    } description: {
                        Text("Open a PDF to select a figure or save a page.")
                    } actions: {
                        Button("Open PDF…") { reader.importing = true }.buttonStyle(.borderedProminent)
                        Button("Open Sample") { reader.openSample() }
                    }
                }
                if let busy = reader.busy {
                    ProgressView(busy)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if reader.selecting {
                    Label("Drag around a figure with your finger or Apple Pencil.", systemImage: "viewfinder")
                        .font(.callout).padding()
                        .frame(maxWidth: .infinity).background(.bar)
                } else if reader.document?.allowsCopying == false {
                    Label("Copying is disabled for this PDF.", systemImage: "lock")
                        .font(.callout).padding().frame(maxWidth: .infinity).background(.bar)
                } else if let discovery = reader.discovery {
                    DiscoverBar(reader: reader, source: discovery)
                        .id(ObjectIdentifier(discovery))
                        .disabled(!reader.canExtract)
                }
            }
            .navigationTitle(reader.selecting ? "Select Area" : reader.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { controls }
        }
        .navigationSplitViewStyle(.balanced)
        .focusedSceneValue(\.reader, reader)
        .onAppear { if reader.document == nil { reader.openSample() } }
        .fileImporter(isPresented: $reader.importing, allowedContentTypes: [.pdf]) { result in
            switch result {
            case .success(let url):
                compact = .detail
                reader.open(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { reader.error = error.localizedDescription }
            }
        }
        .sheet(item: $reader.preview) { item in
            ExportView(item: item)
        }
        .sheet(isPresented: $reader.showingAbout) {
            AboutView()
        }
        .alert("Extract & Interact", isPresented: Binding(get: { reader.error != nil },
                set: { if !$0 { reader.error = nil } })) {
            Button("OK", role: .cancel) { reader.error = nil }
        } message: { Text(reader.error ?? "") }
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        if reader.selecting {
            ToolbarItem(placement: .primaryAction) {
                Button("Cancel", role: .cancel) { reader.selecting = false }
            }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button("Open PDF…", systemImage: "folder") { reader.importing = true }
                    SampleMenu(reader: reader)
                    Divider()
                    Button("About", systemImage: "info.circle") { reader.showingAbout = true }
                } label: {
                    Label("Documents", systemImage: "folder")
                }
                .disabled(!reader.ready)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("Previous Page", systemImage: "chevron.up") { reader.step(-1) }
                        .disabled(!reader.canStep(-1))
                    Button("Next Page", systemImage: "chevron.down") { reader.step(1) }
                        .disabled(!reader.canStep(1))
                    Divider()
                    Button("Fit Width", systemImage: "arrow.left.and.right") { reader.fitWidth() }
                    Button("Extract Page…", systemImage: "doc") { reader.extractPage() }
                        .disabled(!reader.canExtract)
                } label: {
                    Text("\(reader.page + 1) of \(reader.count)").monospacedDigit()
                }
                .accessibilityLabel("Page \(reader.page + 1) of \(reader.count), page options")
                .disabled(!reader.canRead)
                Button("Select Area", systemImage: "viewfinder") { reader.selecting = true }
                    .labelStyle(.titleAndIcon)
                    .disabled(!reader.canExtract)
            }
        }
    }
}

private struct PagesSidebar: View {
    let reader: Reader
    let navigate: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            List(0..<reader.count, id: \.self) { index in
                Button {
                    navigate(index)
                } label: {
                    VStack(spacing: 8) {
                        if let thumbnails = reader.thumbnails {
                            Thumbnail(source: thumbnails, index: index)
                                .id(ThumbnailID(source: ObjectIdentifier(thumbnails), index: index))
                                .frame(maxWidth: 138, maxHeight: 170)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(.tint, lineWidth: index == reader.page ? 3 : 0)
                                }
                                .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                        }
                        Text("Page \(index + 1)")
                            .font(.subheadline.weight(reader.page == index ? .semibold : .regular))
                            .foregroundStyle(index == reader.page ? Color.accentColor : .primary)
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(reader.page == index ? .isSelected : [])
                .contextMenu {
                    Button("Go to Page \(index + 1)", systemImage: "arrow.right") { navigate(index) }
                    Button("Extract Page…", systemImage: "doc") { reader.extract(index, region: .page) }
                        .disabled(!reader.canExtract)
                }
                .id(index)
                .listRowSeparator(.hidden)
            }
            .listStyle(.sidebar)
            .disabled(!reader.canRead)
            .onChange(of: reader.page, initial: true) { _, current in
                proxy.scrollTo(current, anchor: .center)
            }
        }
    }
}

private struct ThumbnailID: Hashable {
    let source: ObjectIdentifier
    let index: Int
}

private struct Thumbnail: View {
    let source: Thumbnails
    let index: Int
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Color(uiColor: .secondarySystemGroupedBackground).aspectRatio(0.82, contentMode: .fit)
            }
        }
        .task {
            if image == nil { image = await source.image(at: index) }
        }
    }
}
