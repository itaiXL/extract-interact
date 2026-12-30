//
//  NativePDFDocumentViewer+Sidebar.swift
//  ExtractInteract
//
//  The viewer's sidebar: thumbnails, outline, notes and search results.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

extension NativePDFDocumentViewer {
    // MARK: - Left Sidebar (Thumbnails, Outline & Search Results)
    var availableSidebarModes: [ViewerSidebarMode] {
        if !search.searchResults.isEmpty || (search.isSearchVisible && !search.searchQuery.isEmpty) {
            return ViewerSidebarMode.allCases
        } else {
            return [.thumbnails, .outline, .notes]
        }
    }
    
    var safeSidebarMode: ViewerSidebarMode {
        if sidebar.sidebarMode == .results && !availableSidebarModes.contains(.results) {
            return .thumbnails
        }
        return sidebar.sidebarMode
    }
    
    var sidebarView: some View {
        VStack(spacing: 0) {
            sidebarModeTabBar
            
            Divider()
            
            switch safeSidebarMode {
            case .thumbnails:
                thumbnailsSidebarView
            case .outline:
                outlineSidebarView
            case .notes:
                notesSidebarView
            case .results:
                searchResultsSidebarView
            }
        }
    }

    private enum SidebarTabStyle {
        case full, short, iconOnly
    }

    @ViewBuilder
    var sidebarModeTabBar: some View {
        ViewThatFits(in: .horizontal) {
            sidebarTabTrack(style: .full)
            sidebarTabTrack(style: .short)
            sidebarTabTrack(style: .iconOnly)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private func sidebarTabTrack(style: SidebarTabStyle) -> some View {
        let isCompact = (style == .iconOnly)
        return HStack(spacing: 2) {
            ForEach(availableSidebarModes) { mode in
                let isSelected = (safeSidebarMode == mode)
                let count = sidebarBadgeCount(for: mode)
                Button {
                    sidebar.sidebarMode = mode
                } label: {
                    HStack(spacing: isCompact ? 3 : 4) {
                        switch style {
                        case .full:
                            Text(mode.rawValue)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        case .short:
                            Text(shortSidebarTabTitle(for: mode))
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        case .iconOnly:
                            Image(systemName: mode.iconName)
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        if count > 0 {
                            Text(verbatim: "\(count)")
                                .font(.system(size: isCompact ? 9 : 9.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, isCompact ? 4 : 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.10))
                                )
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.85))
                    .padding(.horizontal, style == .full ? 8 : (style == .short ? 6 : 4))
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 5.5)
                            .fill(isSelected ? Color.accentColor : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(sidebarTabTooltip(for: mode, count: count))
                .accessibilityLabel(sidebarTabAccessibilityLabel(for: mode, count: count))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func shortSidebarTabTitle(for mode: ViewerSidebarMode) -> String {
        switch mode {
        case .thumbnails: return "Pages"
        case .outline: return "TOC"
        case .notes: return "Notes"
        case .results: return "Hits"
        }
    }

    private func sidebarBadgeCount(for mode: ViewerSidebarMode) -> Int {
        switch mode {
        case .notes: return sidebar.documentAnnotations.count
        case .results: return search.searchResults.count
        case .thumbnails, .outline: return 0
        }
    }

    private func sidebarTabTooltip(for mode: ViewerSidebarMode, count: Int) -> String {
        switch mode {
        case .thumbnails: return "Thumbnails [⌥⌘1]"
        case .outline: return "Table of Contents [⌥⌘2]"
        case .notes: return count > 0 ? "Notes & Highlights (\(count)) [⌥⌘3]" : "Notes & Highlights [⌥⌘3]"
        case .results: return "Search Results (\(count))"
        }
    }

    private func sidebarTabAccessibilityLabel(for mode: ViewerSidebarMode, count: Int) -> String {
        count > 0 ? "\(mode.rawValue), \(count)" : mode.rawValue
    }
    
    // MARK: - 1. Thumbnails Sidebar View
    var thumbnailsSidebarView: some View {
        VStack(spacing: 0) {
            // Filter bar when search has matches
            if !search.searchResults.isEmpty {
                ViewThatFits(in: .horizontal) {
                    thumbnailsSearchFilterBar(compact: false)
                    thumbnailsSearchFilterBar(compact: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.02))
                
                Divider()
            }
            
            let displayedIndices: [Int] = (sidebar.isThumbnailFilterActive && !search.searchResults.isEmpty)
                ? (0..<docState.totalPages).filter { (search.matchesPerPage[$0] ?? 0) > 0 }
                : Array(0..<docState.totalPages)
            
            if displayedIndices.isEmpty && sidebar.isThumbnailFilterActive {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("No matching slides")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Show All Slides") {
                        withAnimation {
                            sidebar.isThumbnailFilterActive = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                // Vertical filmstrip
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(displayedIndices, id: \.self) { idx in
                                Button {
                                    goToPage(idx)
                                } label: {
                                    thumbnailCell(index: idx)
                                        .contentShape(Rectangle())
                                }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Page \(idx + 1)")
                                    .accessibilityValue(thumbnailAccessibilityValue(index: idx))
                                    .accessibilityAddTraits(idx == docState.currentPageIndex ? .isSelected : [])
                                    .id(idx)
                                    .onDrag {
                                        // Dragging a thumbnail out gives that page as a one-page PDF.
                                        singlePageFile(for: idx).flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
                                    }
                                    .contextMenu {
                                        Button("Move Up") { movePage(from: idx, to: idx - 1) }
                                            .disabled(idx == 0)
                                        Button("Move Down") { movePage(from: idx, to: idx + 1) }
                                            .disabled(idx >= docState.totalPages - 1)
                                        Button("Move to Beginning") { movePage(from: idx, to: 0) }
                                            .disabled(idx == 0)
                                        Button("Move to End") { movePage(from: idx, to: docState.totalPages - 1) }
                                            .disabled(idx >= docState.totalPages - 1)
                                        Divider()
                                        Button("Export Page as PDF…") { exportPage(at: idx) }
                                        Divider()
                                        Button("Delete Page…", role: .destructive) { deletePage(at: idx) }
                                            .disabled(docState.totalPages <= 1)
                                    }
                            }
                        }
                        .padding(10)
                    }
                    .onAppear {
                        proxy.scrollTo(docState.currentPageIndex, anchor: .center)
                    }
                    .onChange(of: docState.currentPageIndex) { _, newIdx in
                        // Follow the page immediately. Animating repeated jumps through
                        // a large filmstrip keeps superseded thumbnail cells alive.
                        proxy.scrollTo(newIdx, anchor: .center)
                    }
                }
            }
        }
    }
    
    // MARK: - 2. Outline Sidebar View
    var outlineSidebarView: some View {
        VStack(spacing: 0) {
            // Outline Sidebar Header Bar
            ViewThatFits(in: .horizontal) {
                outlineHeaderBar(compactLevel: 0)
                outlineHeaderBar(compactLevel: 1)
                outlineHeaderBar(compactLevel: 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.02))
            
            Divider()
            
            if sidebar.outlineNodes.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("No Table of Contents")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Automatically detect slide titles & section headings, or create your own.")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 16)
                    
                    Button {
                        smartDetectViewerTOC()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                            Text("Smart Detect Headings")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    
                    Button("➕ Add Heading Manually") {
                        addViewerHeadingManually()
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 11))
                    
                    Button {
                        sidebar.showBulkPasteSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.clipboard")
                            Text("Bulk Paste Outline…")
                        }
                        .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                let sectionCounts = computeOutlineSectionMatchCounts()
                let displayedOutline = (sidebar.isTOCFilterActive && !search.searchResults.isEmpty)
                    ? filterOutlineNodesForMatches(sidebar.outlineNodes, sectionCounts: sectionCounts)
                    : sidebar.outlineNodes
                
                if displayedOutline.isEmpty && sidebar.isTOCFilterActive {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "list.bullet.indent")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                        Text("No matching headings")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Show Full TOC") {
                            withAnimation {
                                sidebar.isTOCFilterActive = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    List {
                        OutlineGroup(displayedOutline, children: \.childrenOptional) { node in
                            Button {
                                jumpToOutlineDestination(node: node)
                            } label: {
                                HStack(spacing: 4) {
                                    if !search.searchQuery.isEmpty && node.title.localizedCaseInsensitiveContains(search.searchQuery) {
                                        Text(highlightedSnippet(snippet: node.title, query: search.searchQuery))
                                            .font(.system(size: 12))
                                            .lineLimit(2)
                                    } else {
                                        Text(node.title)
                                            .font(.system(size: 12))
                                            .lineLimit(2)
                                    }

                                    Spacer()

                                    if let count = sectionCounts[node.id] {
                                        HStack(spacing: 2) {
                                            Image(systemName: "magnifyingglass")
                                                .font(.system(size: 7, weight: .bold))
                                            Text("\(count)")
                                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                        }
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.yellow))
                                    }

                                    if let p = node.pageIndex {
                                        Text("\(p + 1)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(node.pageIndex == nil)
                            .accessibilityLabel(node.pageIndex.map { "\(node.title), page \($0 + 1)" } ?? node.title)
                            .accessibilityValue(sectionCounts[node.id].map { "\($0) matches" } ?? "")
                            .listRowBackground(Color.clear)
                            .contextMenu {
                                Button {
                                    jumpToOutlineDestination(node: node)
                                } label: {
                                    Label("Jump to Heading", systemImage: "arrow.right.circle")
                                }
                                
                                Divider()
                                
                                Button {
                                    beginRenameOutlineNode(node)
                                } label: {
                                    Label("Rename…", systemImage: "pencil")
                                }
                                
                                Button {
                                    beginAddSubheading(to: node.id)
                                } label: {
                                    Label("Add Subheading…", systemImage: "plus.circle")
                                }
                                
                                Button {
                                    insertHeadingAfter(nodeId: node.id)
                                } label: {
                                    Label("Insert Heading Below", systemImage: "text.badge.plus")
                                }
                                
                                Divider()
                                
                                Button {
                                    promoteOutlineNode(nodeId: node.id)
                                } label: {
                                    Label("Promote (Outdent)", systemImage: "arrow.left.to.line")
                                }
                                
                                Button {
                                    demoteOutlineNode(nodeId: node.id)
                                } label: {
                                    Label("Demote (Indent)", systemImage: "arrow.right.to.line")
                                }
                                
                                Divider()
                                
                                Button(role: .destructive) {
                                    deleteOutlineNode(nodeId: node.id)
                                } label: {
                                    Label("Delete Heading", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
            }
        }
    }

    // MARK: - 2b. Notes & Highlights Sidebar View
    var notesSidebarView: some View {
        VStack(spacing: 0) {
            // Header: Count + Export Study Guide button
            HStack(spacing: 6) {
                Text("\(sidebar.documentAnnotations.count) item\(sidebar.documentAnnotations.count == 1 ? "" : "s")")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                
                Spacer(minLength: 4)
                
                Button {
                    exportStudyGuideMarkdownAction()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Export Study Guide", systemImage: "square.and.arrow.up")
                            .font(.caption2.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                        Label("Export", systemImage: "square.and.arrow.up")
                            .font(.caption2.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(sidebar.documentAnnotations.isEmpty)
                .help("Export all highlights and notes as a Markdown study guide for Obsidian, Notion, or Apple Notes")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))
            
            Divider()
            
            if sidebar.documentAnnotations.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "note.text")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text("No Highlights or Notes")
                        .font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                    Text("Select text to highlight (H), or press N to place a sticky note on any slide.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        let grouped = Dictionary(grouping: sidebar.documentAnnotations, by: { $0.pageIndex })
                        let sortedPages = grouped.keys.sorted()
                        
                        ForEach(sortedPages, id: \.self) { pageIdx in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Slide / Page \(pageIdx + 1)")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        goToPage(pageIdx)
                                    } label: {
                                        Text("Jump")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color.accentColor)
                                }
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                                
                                ForEach(grouped[pageIdx] ?? [], id: \.id) { record in
                                    Button {
                                        jumpToAnnotation(record)
                                        if record.style == .freeText {
                                            (docState.primaryPDFView as? CustomPDFView)?.selectTextAnnotation(matching: record.id, onPage: record.pageIndex)
                                        } else if record.style == .note || ((record.style == .highlight || record.style == .underline || record.style == .strikeOut) && !record.noteText.isEmpty) {
                                            tools.activePopoverRecord = record
                                        }
                                    } label: {
                                        HStack(alignment: .top, spacing: 6) {
                                            VStack(spacing: 3) {
                                                Circle()
                                                    .fill(record.color.swiftUIColor)
                                                    .frame(width: 8, height: 8)
                                                if record.style != .freeText {
                                                    Image(systemName: record.style.iconName)
                                                        .font(.system(size: 8.5, weight: .semibold))
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.top, 3)
                                            
                                            VStack(alignment: .leading, spacing: 2) {
                                                if record.style == .freeText {
                                                    HStack(spacing: 4) {
                                                        Image(systemName: "character.textbox")
                                                            .font(.system(size: 10, weight: .semibold))
                                                            .foregroundStyle(Color.blue)
                                                        Text(record.noteText.isEmpty ? "(Empty text box)" : record.noteText)
                                                            .font(.system(size: 11, weight: .medium))
                                                            .lineLimit(2)
                                                            .foregroundStyle(.primary)
                                                    }
                                                } else {
                                                    if !record.selectedText.isEmpty {
                                                        Text("\"\(record.selectedText)\"")
                                                            .font(.system(size: 11, design: .serif))
                                                            .lineLimit(2)
                                                            .foregroundStyle(.primary)
                                                    }
                                                    if !record.noteText.isEmpty && record.noteText != record.selectedText {
                                                        Text(record.noteText)
                                                            .font(.system(size: 11))
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(3)
                                                    } else if record.selectedText.isEmpty && record.noteText.isEmpty {
                                                        Text("(Empty note)")
                                                            .font(.system(size: 11).italic())
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                            }
                                            
                                            Spacer(minLength: 0)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(6)
                                        .background(Color.primary.opacity(0.04))
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .contentShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        if record.style == .freeText {
                                            Button("Select Text on Slide") {
                                                jumpToAnnotation(record)
                                                (docState.primaryPDFView as? CustomPDFView)?.selectTextAnnotation(matching: record.id, onPage: record.pageIndex)
                                            }
                                        } else {
                                            Button("Open Note Pop-out") {
                                                jumpToAnnotation(record)
                                                tools.activePopoverRecord = record
                                            }
                                        }
                                        Button("Copy Text") {
                                            let text = record.noteText.isEmpty ? record.selectedText : record.noteText
                                            let pb = NativePDFExtractor.activePasteboard
                                            pb.clearContents()
                                            pb.setString(text, forType: .string)
                                            showToast("✓ Copied note to clipboard")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            if let ann = record.annotation,
                                               let pg = record.page ?? docState.pdfDocument?.page(at: record.pageIndex) {
                                                PDFAnnotationEngine.shared.removeAnnotation(ann, from: pg, undoManager: docState.primaryPDFView?.window?.undoManager)
                                                scheduleAutoSave(annotationPage: record.pageIndex)
                                                reloadDocumentAnnotations(page: record.pageIndex)
                                                (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                                                showToast("✓ Annotation removed")
                                            }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                            .padding(.bottom, 6)
                        }
                    }
                    .padding(8)
                }
            }
        }
    }

    func jumpToAnnotation(_ record: StudentAnnotationRecord) {
        goToPage(record.pageIndex)
        guard let doc = docState.pdfDocument,
              let page = doc.page(at: record.pageIndex),
              !record.rect.isEmpty else { return }
        let pageBounds = page.bounds(for: docState.primaryPDFView?.displayBox ?? .mediaBox)
        let pt = CGPoint(
            x: max(pageBounds.minX, record.rect.minX - 24),
            y: min(pageBounds.maxY, record.rect.maxY + 48)
        )
        docState.primaryPDFView?.go(to: PDFDestination(page: page, at: pt))
    }

    // MARK: - 3. Search Results Sidebar View
    var searchResultsSidebarView: some View {
        VStack(spacing: 0) {
            // Header Info Bar
            ViewThatFits(in: .horizontal) {
                searchResultsHeaderBar(compact: false)
                searchResultsHeaderBar(compact: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.02))
            
            Divider()
            
            if search.searchResults.isEmpty && !search.isSearching {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("No Matches Found")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    
                    if !search.isFuzzySearch {
                        Text("Try enabling Fuzzy search for typos, diacritics, or OCR variations.")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                        
                        Button {
                            search.isFuzzySearch = true
                            performSearch(query: search.searchQuery, isFuzzy: true)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                Text("Search with Fuzzy")
                            }
                            .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(Array(search.searchResults.enumerated()), id: \.element.id) { index, match in
                                searchResultRow(match: match, index: index)
                                    .onTapGesture {
                                        search.currentSearchIndex = index
                                        focusMatch(at: index)
                                    }
                            }
                        }
                        .id(search.searchGeneration)
                        .padding(8)
                    }
                    .onChange(of: search.currentSearchIndex) { _, newIndex in
                        guard search.searchResults.indices.contains(newIndex) else { return }
                        let targetID = search.searchResults[newIndex].id
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
            }
        }
    }
    
    func searchResultRow(match: PDFSearchMatch, index: Int) -> some View {
        let isSelected = index == search.currentSearchIndex
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(verbatim: "#\(index + 1)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                
                Text(verbatim: "Slide \(match.pageIndex + 1)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                
                Spacer()
                
                if !match.isExact {
                    Text("Fuzzy")
                        .font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.15))
                        .foregroundStyle(Color.purple)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                
                Text(match.layer == .digitalText ? "Digital" : "OCR")
                    .font(.system(size: 8, weight: .bold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(match.layer == .digitalText ? Color.blue.opacity(0.15) : Color.orange.opacity(0.2))
                    .foregroundStyle(match.layer == .digitalText ? Color.blue : Color.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            
            Text(highlightedSnippet(snippet: match.snippet, query: match.matchedText.isEmpty ? search.searchQuery : match.matchedText))
                .font(.system(size: 11))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
    }
    
    func highlightedSnippet(snippet: String, query: String) -> AttributedString {
        var attr = AttributedString(snippet)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attr }
        
        let tokens = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { $0.count >= 2 }
        let searchQueries = tokens.isEmpty ? [trimmed] : ([trimmed] + tokens)
        
        for q in searchQueries {
            var searchStart = snippet.startIndex
            while searchStart < snippet.endIndex,
                  let range = snippet.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<snippet.endIndex) {
                if let attrRange = Range(range, in: attr) {
                    attr[attrRange].backgroundColor = Color.yellow.opacity(0.4)
                    attr[attrRange].foregroundColor = Color.primary
                    attr[attrRange].inlinePresentationIntent = .stronglyEmphasized
                }
                searchStart = range.upperBound
            }
        }
        return attr
    }
    
    func computeOutlineSectionMatchCounts() -> [UUID: Int] {
        guard !search.searchResults.isEmpty, !search.matchesPerPage.isEmpty else { return [:] }
        let flat = flattenOutline(nodes: sidebar.outlineNodes)
        guard !flat.isEmpty else { return [:] }

        let sortedPages = search.matchesPerPage.keys.sorted()
        var prefixCounts = [Int](repeating: 0, count: sortedPages.count + 1)
        for (i, p) in sortedPages.enumerated() {
            prefixCounts[i + 1] = prefixCounts[i] + (search.matchesPerPage[p] ?? 0)
        }

        func lowerBound(_ target: Int) -> Int {
            var lo = 0, hi = sortedPages.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if sortedPages[mid] < target { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(flat.count)
        for (idx, node) in flat.enumerated() {
            guard let page = node.pageIndex, page >= 0, page < docState.totalPages else { continue }
            let endPage: Int
            if let nextPeerOrHigher = flat.dropFirst(idx + 1).first(where: { $0.level <= node.level && ($0.pageIndex ?? -1) > page }),
               let nextPage = nextPeerOrHigher.pageIndex {
                endPage = min(docState.totalPages, nextPage)
            } else {
                endPage = docState.totalPages
            }
            guard page < endPage else { continue }
            let total = prefixCounts[lowerBound(endPage)] - prefixCounts[lowerBound(page)]
            if total > 0 {
                counts[node.id] = total
            }
        }
        return counts
    }

    func flattenOutline(nodes: [TOCItemNode]) -> [TOCItemNode] {
        var result: [TOCItemNode] = []
        for node in nodes {
            result.append(node)
            if !node.children.isEmpty {
                result.append(contentsOf: flattenOutline(nodes: node.children))
            }
        }
        return result
    }
    
    func filterOutlineNodesForMatches(_ nodes: [TOCItemNode], sectionCounts: [UUID: Int]) -> [TOCItemNode] {
        var filtered: [TOCItemNode] = []
        for node in nodes {
            let filteredChildren = filterOutlineNodesForMatches(node.children, sectionCounts: sectionCounts)
            let hasSectionMatches = sectionCounts[node.id] != nil
            let titleMatches = !search.searchQuery.isEmpty && node.title.localizedCaseInsensitiveContains(search.searchQuery)
            if hasSectionMatches || titleMatches || !filteredChildren.isEmpty {
                var copy = node
                copy.children = filteredChildren
                filtered.append(copy)
            }
        }
        return filtered
    }
    
    private func thumbnailAccessibilityValue(index: Int) -> String {
        var details: [String] = []
        if docState.bookmarkedPages.contains(index) { details.append("Bookmarked") }
        if let count = search.matchesPerPage[index], count > 0 {
            details.append(count == 1 ? "1 match" : "\(count) matches")
            if sidebar.isThumbnailFilterActive, let first = search.searchResults.first(where: { $0.pageIndex == index }) {
                details.append(first.snippet)
            }
        }
        return details.joined(separator: ", ")
    }

    // MARK: - Thumbnail Cell
    func thumbnailCell(index: Int) -> some View {
        let isSelected = index == docState.currentPageIndex
        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if let doc = docState.pdfDocument, let page = doc.page(at: index) {
                    ThumbnailImageLoader(document: doc, page: page, index: index, background: docState.backgroundDocument)
                        .id(SlideThumbnailCache.key(for: doc))
                } else {
                    Rectangle()
                        .fill(Color.primary.opacity(0.05))
                        .aspectRatio(1.33, contentMode: .fit)
                }
                
                // Search match count badge
                if let matchCount = search.matchesPerPage[index], matchCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 8, weight: .bold))
                        Text("\(matchCount)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.yellow)
                            .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
                    )
                    .padding(4)
                }

                // Bookmark ribbon badge
                if docState.bookmarkedPages.contains(index) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isSelected ? 2.5 : 1)
            )
            .shadow(color: isSelected ? Color.accentColor.opacity(0.3) : Color.black.opacity(0.08), radius: isSelected ? 4 : 2, x: 0, y: 1)
            
            Text("\(index + 1)")
                .font(.system(size: 10, weight: isSelected ? .bold : .regular, design: .monospaced))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            
            // Context snippet preview when filtered to matches
            if sidebar.isThumbnailFilterActive, let firstMatch = search.searchResults.first(where: { $0.pageIndex == index }) {
                Text(firstMatch.snippet)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Responsive Single-Line Sidebar Headers

    private func thumbnailsSearchFilterBar(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    sidebar.isThumbnailFilterActive.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sidebar.isThumbnailFilterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(sidebar.isThumbnailFilterActive ? Color.accentColor : Color.secondary)
                    Text(sidebar.isThumbnailFilterActive ? (compact ? "Matching" : "Matching Only") : (compact ? "Filter" : "Filter Matches"))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(sidebar.isThumbnailFilterActive ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.05))
                .foregroundStyle(sidebar.isThumbnailFilterActive ? Color.accentColor : Color.primary)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("Collapse non-matching slides and show only slides containing search hits")

            Spacer(minLength: 4)

            let total = docState.totalPages
            let matchPages = search.matchesPerPage.count
            Text(verbatim: compact ? "\(matchPages)/\(total)" : "\(matchPages) of \(total) \(total == 1 ? "slide" : "slides")")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func outlineHeaderBar(compactLevel: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                smartDetectViewerTOC()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10))
                    if compactLevel == 0 {
                        Text("Smart TOC")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else if compactLevel == 1 {
                        Text("TOC")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.12))
                .foregroundStyle(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("Automatically detect headings and build Table of Contents")
            .accessibilityLabel("Smart TOC")

            Button {
                addViewerHeadingManually()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("Add heading at current slide [Page \(docState.currentPageIndex + 1)]")
            .accessibilityLabel("Add heading at current slide")

            Button {
                sidebar.showBulkPasteSheet = true
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("Bulk paste / manually input table of contents")
            .accessibilityLabel("Bulk paste table of contents")

            // Filter outline button when search has results
            if !search.searchResults.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        sidebar.isTOCFilterActive.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: sidebar.isTOCFilterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(.system(size: 10))
                        if compactLevel == 0 {
                            Text(sidebar.isTOCFilterActive ? "Matching" : "Filter")
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(sidebar.isTOCFilterActive ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06))
                    .foregroundStyle(sidebar.isTOCFilterActive ? Color.accentColor : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help("Filter TOC to sections containing search matches")
                .accessibilityLabel("Filter table of contents")
            }

            Spacer(minLength: 4)

            if !sidebar.outlineNodes.isEmpty {
                Menu {
                    Button {
                        embedViewerTOCToFile(overwrite: true)
                    } label: {
                        Label("Embed into PDF (Overwrite)", systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard")
                    }
                    Button {
                        embedViewerTOCToFile(overwrite: false)
                    } label: {
                        Label("Save Copy with TOC…", systemImage: "doc.badge.plus")
                    }
                    Divider()
                    Button {
                        exportViewerTOCMarkdown()
                    } label: {
                        Label("Copy as Markdown", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 10))
                        if compactLevel < 2 {
                            Text("Embed")
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.15))
                    .foregroundStyle(.green)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: true, vertical: false)
                .help("Embed Table of Contents directly into PDF")
                .accessibilityLabel("Embed Table of Contents")
            }
        }
    }

    private func searchResultsHeaderBar(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            if search.isSearching {
                ProgressView().controlSize(.small)
                Text(search.searchStatus).monospacedDigit()
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else if search.searchResults.isEmpty {
                Text("No matches")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                let count = search.searchResults.count
                let slideCount = search.matchesPerPage.count
                Text(verbatim: "\(count) \(count == 1 ? "match" : "matches")")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !compact {
                    Text(verbatim: "(\(slideCount) \(slideCount == 1 ? "slide" : "slides"))")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            Spacer(minLength: 4)

            if !search.searchResults.isEmpty {
                let total = search.searchResults.count
                let current = search.currentSearchIndex + 1
                Text(verbatim: compact ? "\(current)/\(total)" : "\(current) of \(total)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}
