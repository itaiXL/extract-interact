import SwiftUI
import UniformTypeIdentifiers

private struct ExportFile: FileDocument {
    static let readableContentTypes: [UTType] = [.png, .pdf]
    let data: Data

    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw ReaderError.unreadable }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ExportView: View {
    let item: Extraction
    @Environment(\.dismiss) private var dismiss
    @State private var format = UTType.png
    @State private var output: ExportFile?
    @State private var saving = false
    @State private var encoding = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(decorative: item.image, scale: 1)
                    .resizable().scaledToFit()
                    .shadow(color: .black.opacity(0.13), radius: 6, y: 2)
                    .accessibilityLabel("Preview of \(item.name)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("\(item.image.width) × \(item.image.height) pixels")
                    .font(.subheadline).foregroundStyle(.secondary)
                Picker("Format", selection: $format) {
                    Text("PNG").tag(UTType.png)
                    Text("PDF").tag(UTType.pdf)
                }
                .pickerStyle(.segmented)
                .disabled(encoding)
                Text(format == .png ? "Save an image of the selection." : "Save the selection as a flattened, single-page PDF.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(24)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if encoding { ProgressView() }
                    else { Button("Save…") { save() } }
                }
            }
        }
        .fileExporter(isPresented: $saving, document: output, contentType: format,
                      defaultFilename: item.name, onCompletion: { result in
            switch result {
            case .success: dismiss()
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { failure = error.localizedDescription }
            }
        })
        .alert("Couldn’t Save", isPresented: Binding(get: { failure != nil },
                set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func save() {
        encoding = true
        Task {
            defer { encoding = false }
            do {
                let bytes = try await Task.detached(priority: .userInitiated) { [item, format] in
                    try format == .png ? item.png() : item.flattenedPDF()
                }.value
                output = ExportFile(bytes)
                saving = true
            } catch { failure = error.localizedDescription }
        }
    }
}
