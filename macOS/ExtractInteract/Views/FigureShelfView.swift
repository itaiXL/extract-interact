//
//  FigureShelfView.swift
//  ExtractInteract
//
//  A strip along the bottom of the viewer that collects figures from different pages, so they can
//  be copied side by side, saved together or dragged out one by one.
//

import SwiftUI
import AppKit

/// One collected figure. The PNG on disk backs dragging, Quick Look and "Save All".
struct FigureShelfItem: Identifiable, Equatable {
    let id: UUID
    let image: NSImage
    let pageIndex: Int
    let fileURL: URL
    var hotspot: Hotspot? = nil

    static func == (lhs: FigureShelfItem, rhs: FigureShelfItem) -> Bool {
        lhs.id == rhs.id
    }
}

struct FigureShelfView: View {
    let items: [FigureShelfItem]
    var onCopy: (FigureShelfItem) -> Void = { _ in }
    var onPlaceOnSlide: (FigureShelfItem) -> Void = { _ in }
    var onQuickLook: (FigureShelfItem) -> Void = { _ in }
    var onRemove: (FigureShelfItem) -> Void = { _ in }
    var onGoToPage: (FigureShelfItem) -> Void = { _ in }
    var onCopyAll: () -> Void = {}
    var onCopyVertical: () -> Void = {}
    var onCopyGrid: () -> Void = {}
    var onSaveAll: () -> Void = {}
    var onClear: () -> Void = {}

    private let thumbnailHeight: CGFloat = 54

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Shelf")
                        .font(.system(size: 11, weight: .semibold))
                    Text(items.count == 1 ? "1 figure" : "\(items.count) figures")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 58, alignment: .leading)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            thumbnail(for: item, order: index + 1)
                        }
                    }
                    .padding(.vertical, 6)
                }

                HStack(spacing: 6) {
                    Button("Side by Side", action: onCopyAll)
                        .disabled(items.count < 2)
                        .help("Copy all shelf figures stitched horizontally side by side")
                    Button("Stacked", action: onCopyVertical)
                        .disabled(items.count < 2)
                        .help("Copy all shelf figures stitched vertically stacked")
                    Button("2× Grid", action: onCopyGrid)
                        .disabled(items.count < 2)
                        .help("Copy all shelf figures arranged in a balanced 2-column grid")
                    Button("Save All…", action: onSaveAll)
                        .help("Save every figure on the shelf as a PNG in a folder you choose")
                }
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear the shelf and page multi-selection")
                .accessibilityLabel("Clear shelf")
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .frame(height: thumbnailHeight + 14)
            .background(.bar)
        }
    }

    private func thumbnail(for item: FigureShelfItem, order: Int) -> some View {
        Image(nsImage: item.image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: thumbnailHeight)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.purple.opacity(0.55), lineWidth: 1.2)
            )
            .overlay(alignment: .topLeading) {
                Text("#\(order)")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.purple, in: Capsule())
                    .padding(3)
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    onPlaceOnSlide(item)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white, Color.teal)
                }
                .buttonStyle(.plain)
                .padding(2)
                .help("Place this figure onto the current slide")
                .accessibilityLabel("Place on Current Slide")
            }
            .overlay(alignment: .bottomTrailing) {
                Text("\(item.pageIndex + 1)")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.regularMaterial, in: Capsule())
                    .padding(3)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { onQuickLook(item) }
            .onTapGesture { onCopy(item) }
            .onDrag { NSItemProvider(contentsOf: item.fileURL) ?? NSItemProvider() }
            .contextMenu {
                Button("Place on Current Slide") { onPlaceOnSlide(item) }
                Button("Copy") { onCopy(item) }
                Button("Quick Look") { onQuickLook(item) }
                Button("Go to Page \(item.pageIndex + 1)") { onGoToPage(item) }
                Divider()
                Button("Remove from Shelf") { onRemove(item) }
            }
            .help("Figure from page \(item.pageIndex + 1). Click to copy, click + or drag onto slide to place, double-click to preview.")
            .accessibilityLabel("Figure from page \(item.pageIndex + 1)")
    }
}
