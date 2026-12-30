import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct WelcomeDropView: View {
    @State private var viewerCommands = ViewerCommandCenter.shared
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "doc.viewfinder.fill")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                Text("Extract & Interact")
                    .font(.system(size: 22, weight: .bold))

                Text("Copy figures, edit images, recognize text and annotate PDFs.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .padding(.top, 8)

            VStack(spacing: 12) {
                Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "arrow.down.doc")
                    .font(.system(size: 28))
                    .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary)

                Text(isDropTargeted ? "Drop PDF to Open" : "Drop a PDF file here")
                    .font(.headline)

                Button {
                    viewerCommands.presentOpenPanel()
                } label: {
                    Label("Open PDF…", systemImage: "folder")
                        .frame(minWidth: 130)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("o", modifiers: [.command])
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .padding(.horizontal, 20)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6, 4])
                    )
            )
            .onDrop(of: [.fileURL, .pdf, .data, .item], delegate: PDFFileDropDelegate(
                onDropURL: { droppedURL in
                    SecurityScopedBookmarkStore.shared.saveBookmark(for: droppedURL)
                    PDFDocumentWindowManager.shared.openViewer(for: droppedURL)
                    AppDelegate.hideWelcomeWindows()
                },
                isTargeted: $isDropTargeted
            ))

            if !viewerCommands.recentDocuments.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Recent PDFs")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear") {
                            viewerCommands.clearRecentDocuments()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(viewerCommands.recentDocuments.prefix(6), id: \.self) { url in
                                Button {
                                    viewerCommands.open(url)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "doc.richtext")
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(url.lastPathComponent)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .lineLimit(1)
                                            Text(url.deletingLastPathComponent().path)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 165)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 380, idealHeight: 480)
    }
}
