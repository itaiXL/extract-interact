//
//  NativePDFDocumentViewer+WindowToolbar.swift
//  ExtractInteract
//
//  The real window toolbar of a standalone viewer window. These are ordinary toolbar items, so the
//  system lays them out, moves what does not fit into the overflow menu, and keeps them correct in
//  full screen. The viewer embedded in PDF Studio keeps the hand-built bar in `+Toolbar.swift`.
//

import SwiftUI
import PDFKit
import AppKit

extension NativePDFDocumentViewer {

    /// Title-bar subtitle: where the reader is, whether Edit Mode is active, and whether there is something unsaved.
    var windowSubtitle: String {
        guard docState.pdfDocument != nil else { return "" }
        let editSuffix = tools.isImageEditModeActive ? " · Edit Mode" : ""
        let saveSuffix = docState.savingStatusText.map { " · \($0)" } ?? ""
        return "Page \(docState.currentPageIndex + 1) of \(max(1, docState.totalPages))\(editSuffix)\(documentStatusSuffix)\(saveSuffix)"
    }

    @ToolbarContentBuilder
    var windowToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ViewerSection {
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
                    Divider()
                    Button {
                        openNewPDFTab()
                    } label: {
                        Label("Open PDF in New Tab…", systemImage: "plus")
                    }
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
                        Label("Show or Hide Tab Bar", systemImage: "menubar.rectangle")
                    }
                } label: {
                    Label("Sidebar", systemImage: "sidebar.leading")
                }
                .help("Sidebar, tabs and window options")
            }
        }

        ToolbarItem(placement: .navigation) {
            let totalPageCount = max(1, docState.totalPages)
            let totalPageDigits = String(totalPageCount).count
            let fieldWidth = max(38, CGFloat(totalPageDigits * 9 + 22))
            ViewerSection {
                HStack(spacing: 4) {
                    Button {
                        goToPage(docState.currentPageIndex - 1)
                    } label: {
                        Label("Previous Page", systemImage: "chevron.left")
                    }
                    .disabled(docState.currentPageIndex <= 0)
                    .help("Previous Page [←]")

                    TextField("Page", text: Bindable(docState).pageInputText)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.center)
                        .monospacedDigit()
                        .frame(width: fieldWidth)
                        .focused($isPageInputFocused)
                        .onSubmit { commitPageInput() }
                        .onExitCommand {
                            docState.pageInputText = "\(docState.currentPageIndex + 1)"
                            isPageInputFocused = false
                        }
                        .onChange(of: isPageInputFocused) { _, focused in
                            if !focused { commitPageInput() }
                        }
                        .help("Type a page number and press Return")
                        .accessibilityLabel("Page number")

                    Text(verbatim: "of \(totalPageCount)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()

                    Button {
                        goToPage(docState.currentPageIndex + 1)
                    } label: {
                        Label("Next Page", systemImage: "chevron.right")
                    }
                    .disabled(docState.currentPageIndex >= docState.totalPages - 1)
                    .help("Next Page [→]")
                }
                .fixedSize()
            }
            .id("pager_\(totalPageDigits)")
        }

        ToolbarItemGroup(placement: .automatic) {
            ControlGroup {
                Button {
                    tools.isSmartFitActive = false
                    docState.primaryPDFView?.zoomOut(nil)
                } label: {
                    Label("Zoom Out", systemImage: "minus.magnifyingglass")
                }
                .help("Zoom Out [⌘-]")

                Button {
                    tools.isSmartFitActive = false
                    docState.primaryPDFView?.zoomIn(nil)
                } label: {
                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                }
                .help("Zoom In [⌘+]")
            }

            ViewerSection {
                Menu {
                    Button {
                        tools.isSmartFitActive = true
                        (docState.primaryPDFView as? CustomPDFView)?.applySmartScale(animated: true)
                    } label: {
                        Label("Smart Fit", systemImage: tools.isSmartFitActive ? "checkmark" : "arrow.up.left.and.down.right.magnifyingglass")
                    }
                    Button {
                        tools.isSmartFitActive = false
                        (docState.primaryPDFView as? CustomPDFView)?.fitToWidth(animated: true)
                    } label: {
                        Label("Fit to Width", systemImage: "arrow.left.and.line.vertical.and.arrow.right")
                    }
                    Divider()
                    Button {
                        tools.isContinuousScroll.toggle()
                    } label: {
                        Label(tools.isContinuousScroll ? "Single Page" : "Continuous Scroll", systemImage: tools.isContinuousScroll ? "rectangle" : "rectangle.grid.1x2")
                    }
                } label: {
                    Label("View Options", systemImage: "arrow.up.left.and.down.right.magnifyingglass")
                }
                .help("Page fit and scrolling")
            }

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
                    ForEach(StudentHighlightColor.allCases) { color in
                        Button {
                            tools.activeHighlightColor = color
                            tools.isHighlighterActive = true
                        } label: {
                            Label(color.rawValue, systemImage: tools.activeHighlightColor == color ? "checkmark.circle.fill" : "circle.fill")
                        }
                    }
                }
            } label: {
                Label(tools.activeMarkupStyle.rawValue, systemImage: highlighterSymbolName)
                    .foregroundStyle(tools.isHighlighterActive ? tools.activeHighlightColor.swiftUIColor : Color.primary)
            } primaryAction: {
                triggerHighlightOrToggleHighlighter()
            }
            // Not in a ViewerSection: the toolbar draws a menu with a primary action differently when it is wrapped.
            .help("Mark up the selected text, or switch the highlighter on [H]. Hold for style and colour.")

            ViewerSection {
                Toggle(isOn: Binding(
                    get: { tools.isImageEditModeActive },
                    set: { active in
                        if active != tools.isImageEditModeActive {
                            toggleImageEditMode()
                        }
                    }
                )) {
                    Label(
                        tools.isImageEditModeActive ? "Editing Slide" : "Edit Slide",
                        systemImage: tools.isImageEditModeActive ? "square.and.pencil.circle.fill" : "square.and.pencil"
                    )
                    .foregroundStyle(tools.isImageEditModeActive ? Color.teal : Color.primary)
                }
                .tint(.teal)
                .help("Toggle Slide Edit Mode [E]: move, resize, copy/paste, or delete figures and edit text directly on the slide")
            }

            ViewerSection {
                Toggle(isOn: Binding(
                    get: { tools.isMarkupBarVisible },
                    set: { visible in withAnimation(.easeInOut(duration: 0.16)) { tools.isMarkupBarVisible = visible } }
                )) {
                    Label("Markup Toolbar", systemImage: "pencil.tip.crop.circle")
                }
                .help("Show or hide the markup toolbar [⇧⌘A]")
            }

            ViewerSection {
                Button {
                    toggleBookmarkForCurrentPage()
                } label: {
                    Label("Bookmark", systemImage: docState.bookmarkedPages.contains(docState.currentPageIndex) ? "bookmark.fill" : "bookmark")
                }
                .accessibilityLabel(bookmarkActionLabel)
                .help(bookmarkActionLabel + " [⌘D]")
            }

            Button {
                toggleSearch()
            } label: {
                Label("Find", systemImage: "magnifyingglass")
            }
            .help("Find in document [⌘F]")

            ViewerSection {
                actionsGroupCompactMenu
            }
        }
    }

    private var highlighterSymbolName: String {
        switch tools.activeMarkupStyle {
        case .underline: return "underline"
        case .strikeOut: return "strikethrough"
        default: return "highlighter"
        }
    }
}
