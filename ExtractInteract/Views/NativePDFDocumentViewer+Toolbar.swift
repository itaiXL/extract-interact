//
//  NativePDFDocumentViewer+Toolbar.swift
//  ExtractInteract
//
//  The viewer's top toolbar, markup bar, and control ribbon.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

extension NativePDFDocumentViewer {
    // MARK: - 1. Unified Top Toolbar (Preview.app Native Window Bar)
    func unifiedTopToolbar(width: CGFloat) -> some View {
        let isMedium = width >= 860
        let leftInset: CGFloat = isEmbedded ? 12 : 78
        
        return HStack(spacing: 8) {
            // 1. Sidebar mode & visibility dropdown menu
            Menu {
                Button {
                    sidebar.isSidebarVisible = true
                    sidebar.sidebarMode = .thumbnails
                } label: {
                    Label("Thumbnails", systemImage: "rectangle.grid.1x2")
                }
                Button {
                    sidebar.isSidebarVisible = true
                    sidebar.sidebarMode = .outline
                } label: {
                    Label("Table of Contents", systemImage: "list.bullet")
                }
                Button {
                    sidebar.isSidebarVisible = true
                    sidebar.sidebarMode = .notes
                } label: {
                    Label(sidebar.documentAnnotations.isEmpty ? "Notes & Highlights" : "Notes & Highlights (\(sidebar.documentAnnotations.count))", systemImage: "note.text")
                }
                Divider()
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        sidebar.isSidebarVisible.toggle()
                    }
                } label: {
                    Label(sidebar.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.leading")
                }
                if !isEmbedded {
                    Divider()
                    Button {
                        mergeAllWindowsAction()
                    } label: {
                        Label("Merge All Windows into Tabs", systemImage: "rectangle.stack.badge.plus")
                    }
                    Button {
                        moveCurrentTabToNewWindowAction()
                    } label: {
                        Label("Move Tab to New Window", systemImage: "arrow.up.right.and.arrow.down.left.rectangle")
                    }
                    Button {
                        toggleTabBarAction()
                    } label: {
                        Label("Toggle Tab Bar", systemImage: "menubar.rectangle")
                    }
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "sidebar.leading")
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(sidebar.isSidebarVisible ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(sidebar.isSidebarVisible ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("View Options & Sidebar [⇧⌘D]")
            .accessibilityLabel("View Options & Sidebar")
            
            // Standalone Tabs Controls (+ New Tab & Merge Windows)
            if !isEmbedded {
                Button {
                    openNewPDFTab()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Open New PDF in Tab [⌘T]")
                .accessibilityLabel("Open New PDF in Tab")
                
                Button {
                    mergeAllWindowsAction()
                } label: {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Merge All Windows into Tabs [⇧⌘M]")
                .accessibilityLabel("Merge All Windows into Tabs")
            }
            
            // 2. Compact Pager Controls (< 1 / 43 >)
            pagerControls
            
            Spacer(minLength: 8)
            
            // 3. Centered Title & Subtitle (Apple Preview.app standard)
            VStack(spacing: 0) {
                Text(documentDisplayURL.lastPathComponent)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(documentDisplayURL.path)
                
                let saveSuffix = docState.savingStatusText.map { " · \($0)" } ?? ""
                Text("Page \(docState.currentPageIndex + 1) of \(max(1, docState.totalPages))\(documentStatusSuffix)\(saveSuffix)")
                    .font(.system(size: 9.5, weight: docState.saveErrorMessage == nil ? .regular : .semibold))
                    .foregroundStyle(docState.saveErrorMessage == nil ? Color.secondary : Color.red)
                    .help(docState.saveErrorMessage ?? (isShowingConvertedCopy ? "Converted copy. Press ⌘S to save it as a PDF." : ""))
            }
            .frame(maxWidth: .infinity)
            
            Spacer(minLength: 8)
            
            // 4. Zoom Controls
            if isMedium {
                zoomControlsExpanded
            } else {
                zoomControlsCompactMenu
            }
            
            Divider().frame(height: 18)
            
            // 5. Highlighter Quick Button
            studentMarkupHighlighterButton
            
            Divider().frame(height: 18)
            
            // 5.5. Prominent Edit Mode Toggle Button (E)
            Button {
                toggleImageEditMode()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: tools.isImageEditModeActive ? "square.and.pencil.circle.fill" : "square.and.pencil")
                        .font(.system(size: 13, weight: .semibold))
                    if isMedium || tools.isImageEditModeActive {
                        Text(tools.isImageEditModeActive ? "Editing" : "Edit")
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(tools.isImageEditModeActive ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(tools.isImageEditModeActive ? Color.teal : Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Toggle Slide Edit Mode [E]: move, resize, copy/paste, delete figures and edit slide text")
            .accessibilityLabel("Toggle Slide Edit Mode")

            // 6. Preview-Style Markup Toggle Button (Iconic Blue Circular Button)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    tools.isMarkupBarVisible.toggle()
                }
            } label: {
                Image(systemName: tools.isMarkupBarVisible ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tools.isMarkupBarVisible ? Color.accentColor : Color.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .help("Show/Hide Markup Toolbar (Preview standard)")
            .accessibilityLabel("Show/Hide Markup Toolbar")

            // 6b. Bookmark Current Slide (⌘D)
            Button {
                toggleBookmarkForCurrentPage()
            } label: {
                Image(systemName: docState.bookmarkedPages.contains(docState.currentPageIndex) ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(docState.bookmarkedPages.contains(docState.currentPageIndex) ? Color.red : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(docState.bookmarkedPages.contains(docState.currentPageIndex) ? Color.red.opacity(0.15) : Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(bookmarkActionLabel)
            .help(bookmarkActionLabel + " [⌘D]")
            
            // 7. Search Button
            Button {
                toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(search.isSearchVisible ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(search.isSearchVisible ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Find in Document [⌘F]")
            .accessibilityLabel("Find in Document")
            
            // 8. Actions / Share Menu
            actionsGroupCompactMenu
        }
        .padding(.leading, leftInset)
        .padding(.trailing, 12)
        .padding(.vertical, 2)
        .frame(width: width, height: 38)
        .background(NativeVisualEffectView(material: .titlebar, blendingMode: .withinWindow))
    }

    var studentMarkupHighlighterButton: some View {
        HStack(spacing: 0) {
            Button {
                triggerHighlightOrToggleHighlighter()
            } label: {
                HStack(spacing: 3) {
                    let iconName: String = {
                        switch tools.activeMarkupStyle {
                        case .underline: return "underline"
                        case .strikeOut: return "strikethrough"
                        default: return "highlighter"
                        }
                    }()
                    Image(systemName: iconName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tools.isHighlighterActive ? tools.activeHighlightColor.swiftUIColor : Color.primary)
                    Circle()
                        .fill(tools.activeHighlightColor.swiftUIColor)
                        .frame(width: 8, height: 8)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(tools.isHighlighterActive ? tools.activeHighlightColor.swiftUIColor.opacity(0.2) : Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Markup Tool [H / ⌃⌘H]\nClick to apply active markup (\(tools.activeMarkupStyle.rawValue)) to selected text, or drag across text.")
            
            Menu {
                Section("Markup Style") {
                    Button {
                        tools.activeMarkupStyle = .highlight
                        tools.isHighlighterActive = true
                    } label: {
                        Label("Highlight", systemImage: tools.activeMarkupStyle == .highlight ? "checkmark" : "highlighter")
                    }
                    Button {
                        tools.activeMarkupStyle = .underline
                        tools.isHighlighterActive = true
                    } label: {
                        Label("Underline", systemImage: tools.activeMarkupStyle == .underline ? "checkmark" : "underline")
                    }
                    Button {
                        tools.activeMarkupStyle = .strikeOut
                        tools.isHighlighterActive = true
                    } label: {
                        Label("Strikethrough", systemImage: tools.activeMarkupStyle == .strikeOut ? "checkmark" : "strikethrough")
                    }
                }

                Section("Colors") {
                    ForEach(StudentHighlightColor.allCases) { c in
                        Button {
                            tools.activeHighlightColor = c
                            tools.isHighlighterActive = true
                        } label: {
                            Label(c.rawValue, systemImage: tools.activeHighlightColor == c ? "checkmark.circle.fill" : "circle.fill")
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        }
    }

    // MARK: - 2. Native Preview.app-Style Markup Bar
    func previewMarkupToolbar(width: CGFloat) -> some View {
        HStack(spacing: 8) {
            // MARK: - Left Group: Markup Tools
            HStack(spacing: 4) {
                // Selection Tool
                Button {
                    tools.isAddTextBoxModeActive = false
                    tools.isAddNoteModeActive = false
                    tools.isSnipModeActive = false
                    tools.isHighlighterActive = false
                    tools.isLoupeActive = false
                    tools.isImageEditModeActive = false
                    tools.isMultiSelectModeActive = false
                } label: {
                    let isSelectActive = !tools.isAddTextBoxModeActive && !tools.isAddNoteModeActive && !tools.isSnipModeActive && !tools.isHighlighterActive && !tools.isLoupeActive && !tools.isImageEditModeActive && !tools.isMultiSelectModeActive
                    Image(systemName: isSelectActive ? "cursorarrow.rays" : "cursorarrow")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(isSelectActive ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04))
                        .foregroundStyle(isSelectActive ? Color.accentColor : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Selection Tool [Esc]")
                .accessibilityLabel("Selection Tool")
                
                // HD Snip / Crop
                Button {
                    toggleSnipMode()
                } label: {
                    Image(systemName: "crop")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isSnipModeActive ? Color.yellow.opacity(0.25) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isSnipModeActive ? Color.yellow : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("HD Snip [S] — Drag for a page crop, click for a figure, or right-click to upscale")
                .accessibilityLabel("HD Snip Tool")

                // Multi-Figure Select & Stitch Mode (⇧S)
                Button {
                    toggleMultiSelectMode()
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isMultiSelectModeActive ? Color.purple.opacity(0.24) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isMultiSelectModeActive ? Color.purple : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Multi-Select Figures [⇧S] — Click figures or drag marquee to collect & stitch")
                .accessibilityLabel("Multi-Select Figures")

                // Edit / Move Figures Directly on Slide (E)
                Button {
                    toggleImageEditMode()
                } label: {
                    Image(systemName: "photo.badge.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isImageEditModeActive ? Color.teal.opacity(0.24) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isImageEditModeActive ? Color.teal : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Edit Figures [E] — Click/double-click any figure to move, resize, or Delete")
                .accessibilityLabel("Edit Figures")
                
                // Figures
                Button {
                    tools.isImageHotspotsVisible.toggle()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "photo")
                            .font(.system(size: 11, weight: .semibold))
                        let count = (tools.pageHotspots[docState.currentPageIndex] ?? []).filter { $0.kind == .image }.count
                        if count > 0 {
                            Text("(\(count))")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .background(tools.isImageHotspotsVisible ? Color.teal.opacity(0.18) : Color.primary.opacity(0.04))
                    .foregroundStyle(tools.isImageHotspotsVisible ? Color.teal : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Figure Hotspots [F]")
                .accessibilityLabel("Figure Hotspots")

                // Text Blocks Hotspots
                Button {
                    tools.isTextHotspotsVisible.toggle()
                    if tools.isTextHotspotsVisible {
                        ensureTextHotspotsLoaded()
                    }
                    (docState.primaryPDFView as? CustomPDFView)?.isTextHotspotsVisible = tools.isTextHotspotsVisible
                    (docState.primaryPDFView as? CustomPDFView)?.forceRedrawAnnotations()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "text.viewfinder")
                            .font(.system(size: 11, weight: .semibold))
                        let count = (tools.pageHotspots[docState.currentPageIndex] ?? []).filter { $0.kind == .text }.count
                        if count > 0 {
                            Text("(\(count))")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .background(tools.isTextHotspotsVisible ? Color.orange.opacity(0.18) : Color.primary.opacity(0.04))
                    .foregroundStyle(tools.isTextHotspotsVisible ? Color.orange : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Text Blocks Hotspots [T]\nClick any text paragraph to copy clean slide text.")
                
                // Text Tool (Click-to-place from button, or press A / ⌃⌘T for instant insert)
                Button {
                    toggleTextBoxClickToPlaceMode()
                } label: {
                    Image(systemName: "character.textbox")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isAddTextBoxModeActive ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isAddTextBoxModeActive ? Color.accentColor : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Text Tool [Click to place on slide, or press A / ⌃⌘T to insert immediately]")
                
                // Sticky Note Tool
                Button {
                    toggleStickyNoteMode()
                } label: {
                    Image(systemName: "note.text.badge.plus")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isAddNoteModeActive ? Color.yellow.opacity(0.25) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isAddNoteModeActive ? Color.yellow : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Sticky Note Tool [N / ⌃⌘N]")
                .accessibilityLabel("Sticky Note Tool")
                
                // Loupe Magnifier
                Button {
                    tools.isLoupeActive.toggle()
                } label: {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(tools.isLoupeActive ? Color.teal.opacity(0.2) : Color.primary.opacity(0.04))
                        .foregroundStyle(tools.isLoupeActive ? Color.teal : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Loupe Magnifier [`]")
                .accessibilityLabel("Loupe Magnifier")

                // Bookmark Current Slide
                Button {
                    toggleBookmarkForCurrentPage()
                } label: {
                    Image(systemName: docState.bookmarkedPages.contains(docState.currentPageIndex) ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(docState.bookmarkedPages.contains(docState.currentPageIndex) ? Color.red.opacity(0.18) : Color.primary.opacity(0.04))
                        .foregroundStyle(docState.bookmarkedPages.contains(docState.currentPageIndex) ? Color.red : Color.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(bookmarkActionLabel)
                .help(bookmarkActionLabel + " [⌘D]")
            }
            
            Divider().frame(height: 14)
            
            // MARK: - Center/Right Group: Live Text Formatting Controls [Aa]
            HStack(spacing: 5) {
                // Font Size Stepper
                HStack(spacing: 2) {
                    Button {
                        tools.activeFontSize = max(10, tools.activeFontSize - 1)
                        applyActiveTextFormatting()
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 8, weight: .bold))
                            .padding(3)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    .buttonStyle(.plain)
                    
                    Text("\(Int(tools.activeFontSize)) pt")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .frame(width: 34)
                    
                    Button {
                        tools.activeFontSize = min(48, tools.activeFontSize + 1)
                        applyActiveTextFormatting()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 8, weight: .bold))
                            .padding(3)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    .buttonStyle(.plain)
                }
                
                // Bold Toggle
                Button {
                    tools.activeIsBold.toggle()
                    applyActiveTextFormatting()
                } label: {
                    Text("B")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(tools.activeIsBold ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.05))
                        .foregroundStyle(tools.activeIsBold ? Color.accentColor : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help("Bold")
                .accessibilityLabel("Bold")
                
                // Italic Toggle
                Button {
                    tools.activeIsItalic.toggle()
                    applyActiveTextFormatting()
                } label: {
                    Text("I")
                        .font(.system(size: 10, weight: .bold).italic())
                        .frame(width: 18, height: 18)
                        .background(tools.activeIsItalic ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.05))
                        .foregroundStyle(tools.activeIsItalic ? Color.accentColor : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
                .help("Italic")
                .accessibilityLabel("Italic")
                
                // Text Alignment
                Picker("", selection: Bindable(tools).activeAlignment) {
                    Image(systemName: "text.alignleft").tag(NSTextAlignment.left)
                    Image(systemName: "text.aligncenter").tag(NSTextAlignment.center)
                    Image(systemName: "text.alignright").tag(NSTextAlignment.right)
                }
                .pickerStyle(.segmented)
                .frame(width: 68)
                .scaleEffect(0.9)
                .onChange(of: tools.activeAlignment) { _, _ in
                    applyActiveTextFormatting()
                }
                
                // Text Color Swatches
                HStack(spacing: 3) {
                    ForEach(standardTextColors, id: \.self) { col in
                        Button {
                            tools.activeTextColor = col
                            applyActiveTextFormatting()
                        } label: {
                            Circle()
                                .fill(col)
                                .frame(width: 12, height: 12)
                                .overlay(
                                    Circle()
                                        .stroke(tools.activeTextColor == col ? Color.accentColor : Color.primary.opacity(0.2), lineWidth: tools.activeTextColor == col ? 2 : 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    
                    Button {
                        NSColorPanel.shared.color = NSColor(tools.activeTextColor)
                        NSColorPanel.shared.orderFront(nil)
                    } label: {
                        Image(systemName: "paintpalette.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(Circle())
                            .overlay(
                                Circle().stroke(Color.primary.opacity(0.2), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Show macOS Colors Panel…")
                    .accessibilityLabel("Show macOS Colors Panel…")
                }
                
                // Background Card Toggle (Default: OFF / Pure text)
                Button {
                    tools.activeHasBackground.toggle()
                    applyActiveTextFormatting()
                } label: {
                    Image(systemName: tools.activeHasBackground ? "square.inset.filled" : "square")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tools.activeHasBackground ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(tools.activeHasBackground ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help(tools.activeHasBackground ? "Background Fill Active (Click to remove)" : "Add Background Fill to Text Box")
                
                // Delete button (enabled when text annotation is selected)
                if tools.selectedTextAnnotationRecord != nil {
                    Button {
                        let page = tools.selectedTextAnnotationRecord?.pageIndex
                        (docState.primaryPDFView as? CustomPDFView)?.deleteSelectedAnnotation()
                        tools.selectedTextAnnotationRecord = nil
                        reloadDocumentAnnotations(page: page)
                        scheduleAutoSave(annotationPage: page)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.red)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("Delete Selected Text Box [Delete / ⌫]")
                    .accessibilityLabel("Delete Selected Text Box")
                }
            }
            
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .frame(width: width, height: 28)
        .background(NativeVisualEffectView(material: .headerView, blendingMode: .withinWindow))
    }
    
    func applyActiveTextFormatting() {
        let nsColor = NSColor(tools.activeTextColor)
        let didUpdate = (docState.primaryPDFView as? CustomPDFView)?.updateSelectedTextFormatting(
            textColor: nsColor,
            fontSize: tools.activeFontSize,
            isBold: tools.activeIsBold,
            isItalic: tools.activeIsItalic,
            alignment: tools.activeAlignment,
            hasBackground: tools.activeHasBackground,
            backgroundColor: tools.activeHasBackground ? NSColor.systemYellow.withAlphaComponent(0.25) : .clear
        ) ?? false
        if didUpdate {
            scheduleAutoSave(annotationPage: tools.selectedTextAnnotationRecord?.pageIndex ?? docState.currentPageIndex)
        }
    }
    
    // MARK: - Shared Toolbar Sub-Components

    var pagerControls: some View {
        HStack(spacing: 4) {
            Button {
                goToPage(docState.currentPageIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .disabled(docState.currentPageIndex <= 0)
            .help("Previous Page [←]")
            .accessibilityLabel("Previous Page")
            
            HStack(spacing: 3) {
                TextField("", text: Bindable(docState).pageInputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .frame(width: max(26, CGFloat(String(docState.totalPages).count * 9 + 14)))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(isPageInputFocused ? Color(NSColor.textBackgroundColor) : Color.primary.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(isPageInputFocused ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .focused($isPageInputFocused)
                    .onSubmit {
                        commitPageInput()
                    }
                    .onExitCommand {
                        docState.pageInputText = "\(docState.currentPageIndex + 1)"
                        isPageInputFocused = false
                    }
                    .onChange(of: isPageInputFocused) { _, focused in
                        if focused {
                            DispatchQueue.main.async {
                                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                            }
                        } else {
                            commitPageInput()
                        }
                    }
                
                Text("/ \(max(1, docState.totalPages))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .help("Type page number to jump directly (or press ⌥⌘G)")
            .accessibilityLabel("Type page number to jump directly")
            
            Button {
                goToPage(docState.currentPageIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .disabled(docState.currentPageIndex >= docState.totalPages - 1)
            .help("Next Page [→]")
            .accessibilityLabel("Next Page")
        }
        .fixedSize(horizontal: true, vertical: false)
    }
    
    var zoomControlsExpanded: some View {
        HStack(spacing: 4) {
            HStack(spacing: 1) {
                Button {
                    tools.isSmartFitActive = false
                    docState.primaryPDFView?.zoomOut(nil)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .help("Zoom Out [⌘-]")
                .accessibilityLabel("Zoom Out")
                
                Divider().frame(height: 12)
                
                Button {
                    tools.isSmartFitActive = false
                    docState.primaryPDFView?.zoomIn(nil)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .help("Zoom In [⌘+]")
                .accessibilityLabel("Zoom In")
            }
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            
            Menu {
                Button {
                    tools.isSmartFitActive = true
                    (docState.primaryPDFView as? CustomPDFView)?.applySmartScale(animated: true)
                } label: {
                    Label("Smart Adaptive Fit (⌘0)", systemImage: "arrow.up.left.and.down.right.magnifyingglass")
                }
                
                Button {
                    tools.isSmartFitActive = false
                    (docState.primaryPDFView as? CustomPDFView)?.fitToWidth(animated: true)
                } label: {
                    Label("Fit to Width (⌥⌘0)", systemImage: "arrow.left.and.line.vertical.and.arrow.right")
                }
                
                Divider()
                
                Button {
                    tools.isContinuousScroll.toggle()
                } label: {
                    Label(tools.isContinuousScroll ? "Switch to Single Page" : "Switch to Continuous Scroll", systemImage: tools.isContinuousScroll ? "rectangle.grid.1x2" : "rectangle")
                }
            } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .menuStyle(.borderlessButton)
            .help("Page Fit & Display Options")
            .accessibilityLabel("Page Fit & Display Options")
        }
        .fixedSize(horizontal: true, vertical: false)
    }
    
    var zoomControlsCompactMenu: some View {
        Menu {
            Button {
                tools.isSmartFitActive = true
                (docState.primaryPDFView as? CustomPDFView)?.applySmartScale(animated: true)
            } label: {
                Label("Smart Adaptive Fit (⌘0)", systemImage: "arrow.up.left.and.down.right.magnifyingglass")
            }
            
            Button {
                tools.isSmartFitActive = false
                (docState.primaryPDFView as? CustomPDFView)?.fitToWidth(animated: true)
            } label: {
                Label("Fit to Width (⌥⌘0)", systemImage: "arrow.left.and.line.vertical.and.arrow.right")
            }
            
            Divider()
            
            Button {
                tools.isSmartFitActive = false
                docState.primaryPDFView?.zoomIn(nil)
            } label: {
                Label("Zoom In (⌘+)", systemImage: "plus.magnifyingglass")
            }
            
            Button {
                tools.isSmartFitActive = false
                docState.primaryPDFView?.zoomOut(nil)
            } label: {
                Label("Zoom Out (⌘-)", systemImage: "minus.magnifyingglass")
            }
            
            Divider()
            
            Button {
                tools.isContinuousScroll.toggle()
            } label: {
                Label(tools.isContinuousScroll ? "Switch to Single Page" : "Switch to Continuous Scroll", systemImage: tools.isContinuousScroll ? "rectangle.grid.1x2" : "rectangle")
            }
        } label: {
            Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                .font(.system(size: 12))
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Zoom & View Options (⌘0, ⌥⌘0, ⌘+, ⌘-)")
        .accessibilityLabel("Zoom & View Options")
    }
    
    var actionsGroupCompactMenu: some View {
        HStack(spacing: 4) {
            if feedback.isExporting {
                Button {
                    cancelExport()
                } label: {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Cancel")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Cancel ongoing export [⎋ or ⌘.]")
                .accessibilityLabel("Cancel ongoing export")
            } else {
                Menu {
                    Button {
                        copyCurrentSlideHD()
                    } label: {
                        Label("Copy Full Slide (3× Retina) [⇧⌘C]", systemImage: "camera")
                    }
                    
                    Button {
                        copyCurrentSlideText()
                    } label: {
                        Label("Copy Slide Text [⌥⌘C]", systemImage: "doc.on.doc")
                    }
                    
                    Button {
                        runVisionOCR(enhanced: tools.isShiftHeld)
                    } label: {
                        Label(tools.isShiftHeld ? "Enhanced Vision OCR [⌥⇧⌘O]" : "Vision Neural OCR [⇧⌘O]", systemImage: "sparkles")
                    }
                    
                    if let handout = docState.detectedHandout, handout.isMultiSlideHandout {
                        let isSingleSlideHandout = (handout.rows == 1 && handout.columns == 1)
                        Divider()
                        Button {
                            degridHandoutTo1Up()
                        } label: {
                            Label(
                                isSingleSlideHandout
                                    ? "Trim Borders to 1-Up Presentation"
                                    : "De-Grid Handout (\(handout.rows)×\(handout.columns)) to 1-Up",
                                systemImage: isSingleSlideHandout ? "crop" : "rectangle.split.2x2"
                            )
                        }
                    }
                    
                    Divider()
                    
                    Button {
                        saveDocument()
                    } label: {
                        Label("Save PDF Changes [⌘S]", systemImage: "square.and.arrow.down")
                    }
                    
                    Button {
                        saveCopyAs()
                    } label: {
                        Label("Save Copy of PDF… [⇧⌘S]", systemImage: "doc.badge.plus")
                    }
                    
                    Button {
                        openInApplePreview()
                    } label: {
                        Label("Open in macOS Preview [⌥⌘P]", systemImage: "arrow.up.forward.app")
                    }
                    
                    Divider()
                    
                    Button {
                        exportSearchablePDF()
                    } label: {
                        Label("Export Searchable PDF [⌘E]", systemImage: "doc.text.viewfinder")
                    }
                    
                    Button {
                        exportAllNativeImages()
                    } label: {
                        Label("Export All Extracted Figures [⇧⌘E]", systemImage: "photo.stack")
                    }
                    
                    Divider()
                    
                    Button {
                        embedViewerTOCToFile(overwrite: false)
                    } label: {
                        Label("Save Copy with Embedded TOC…", systemImage: "bookmark")
                    }
                    
                    Button {
                        embedViewerTOCToFile(overwrite: true)
                    } label: {
                        Label("Embed TOC in Original PDF", systemImage: "square.and.pencil")
                    }
                    
                    Button {
                        exportViewerTOCMarkdown()
                    } label: {
                        Label("Copy Table of Contents as Markdown", systemImage: "list.bullet.indent")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tools.isShiftHeld ? "photo.stack" : "square.and.arrow.down")
                            .font(.system(size: 12))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("Actions & Export (Copy Slide, OCR, De-Grid, Export PDF & Figures)")
                .accessibilityLabel("Actions & Export")
            }
        }
    }
}
