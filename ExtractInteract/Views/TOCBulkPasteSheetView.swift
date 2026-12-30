//
//  TOCBulkPasteSheetView.swift
//  ExtractInteract
//
//  Interactive sheet for manually typing or bulk-pasting Table of Contents text.
//  Smartly detects Markdown headers, dotted leaders, parenthetical pages, and indentation.
//

import SwiftUI
import AppKit

struct TOCBulkPasteSheetView: View {
    @Binding var isPresented: Bool
    var currentItemCount: Int
    var onApply: (_ items: [PDFTOCItem], _ replaceExisting: Bool) -> Void
    
    @State private var rawText: String = ""
    @State private var startingPage: Int = 1
    @State private var showFormatGuide: Bool = false
    
    private var parsedItems: [PDFTOCItem] {
        PDFOutlineEngine.shared.parseBulkTOCText(rawText, defaultStartPage: startingPage)
    }
    
    private var h1Count: Int { parsedItems.filter { $0.level == 0 }.count }
    private var h2Count: Int { parsedItems.filter { $0.level == 1 }.count }
    private var h3Count: Int { parsedItems.filter { $0.level == 2 }.count }
    private var h4Count: Int { parsedItems.filter { $0.level >= 3 }.count }
    
    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Header
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 20))
                    .foregroundStyle(Color.accentColor)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text("Manual Input & Bulk Paste Table of Contents")
                        .font(.headline)
                    Text("Type or paste headings, markdown outlines, syllabus lines, or dotted titles.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                Spacer()
                
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showFormatGuide.toggle()
                    }
                } label: {
                    Label(showFormatGuide ? "Hide Format Guide" : "Format Guide", systemImage: "questionmark.circle")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                
                Button("Close") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // Format Guide Banner (Collapsible)
            if showFormatGuide {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Accepted Formats (Smart Parser automatically handles any of these):")
                        .font(.caption.bold())
                    
                    HStack(alignment: .top, spacing: 18) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("• Markdown:")
                                .font(.caption.bold())
                            Text("# Topic Title (p. 1)\n## Subtopic Name (p. 5)\n### Detailed Point (p. 8)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text("• Dotted Textbook Lines:")
                                .font(.caption.bold())
                            Text("1. Introduction ......... 1\n2. Clinical Pathology ... 14\n   2.1 Blood Smear ...... 18")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text("• Hyphen, Tab or Plain:")
                                .font(.caption.bold())
                            Text("Cardiology - 12\nPulmonology (page 34)\nNeurology\t50")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.06))
                
                Divider()
            }
            
            // MARK: - Toolbar Controls
            HStack(spacing: 12) {
                Button {
                    if let clip = NativePDFExtractor.activePasteboard.string(forType: .string) {
                        if rawText.isEmpty {
                            rawText = clip
                        } else {
                            rawText += "\n" + clip
                        }
                    }
                } label: {
                    Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                
                Button("Insert Example Template") {
                    rawText = """
                    # 1. Introduction (p. 1)
                    ## 1.1 Scope and Objectives (p. 3)
                    # 2. Clinical Evaluation (p. 12)
                    ## 2.1 Patient History (p. 14)
                    ### 2.1.1 Questionnaire (p. 16)
                    ## 2.2 Physical Examination (p. 20)
                    # 3. Treatment and Protocol (p. 35)
                    """
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                
                if !rawText.isEmpty {
                    Button("Clear") {
                        rawText = ""
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .font(.caption)
                }
                
                Spacer()
                
                // Fallback starting page for lines without page numbers
                HStack(spacing: 4) {
                    Text("Starting Page:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("", value: $startingPage, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 44)
                        .multilineTextAlignment(.center)
                        .font(.system(size: 11, design: .monospaced))
                    Stepper("", value: $startingPage, in: 1...9999)
                        .labelsHidden()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.02))
            
            Divider()
            
            // MARK: - Main Editor & Live Preview Split
            HSplitView {
                // Left: Raw Text Editor
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Editor (Type or Paste)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(rawText.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count) lines")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $rawText)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .background(Color(NSColor.textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                            )
                        
                        if rawText.isEmpty {
                            Text("Type or paste headings here...\n\nExample:\n# 1. Main Topic (p. 1)\n## 1.1 Subtopic (p. 5)\n### 1.1.1 Detail (p. 8)\n# 2. Next Topic - 12\n\nOr simply paste a syllabus or dotted table of contents!")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(10)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .padding(14)
                .frame(minWidth: 320, idealWidth: 440)
                
                // Right: Real-Time Parsed Hierarchy Preview
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Live Parsed Preview")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !parsedItems.isEmpty {
                            Text("\(parsedItems.count) headings • \(h1Count) H1, \(h2Count) H2, \(h3Count) H3\(h4Count > 0 ? ", \(h4Count) H4" : "")")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    
                    if parsedItems.isEmpty {
                        VStack(spacing: 12) {
                            Spacer()
                            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                                .font(.system(size: 32))
                                .foregroundStyle(.tertiary)
                            Text("No Headings Parsed Yet")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("Start typing or paste text on the left to see headings parsed live.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.primary.opacity(0.01))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(parsedItems) { item in
                                    HStack(spacing: 6) {
                                        // Level badge
                                        Text(levelLabel(for: item.level))
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(levelBadgeColor(for: item.level).opacity(0.18))
                                            .foregroundStyle(levelBadgeColor(for: item.level))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                        
                                        // Indent spaces
                                        if item.level > 0 {
                                            Text(String(repeating: "  ", count: min(4, item.level)))
                                                .font(.system(size: 11, design: .monospaced))
                                        }
                                        
                                        // Title
                                        Text(item.title)
                                            .font(.system(size: 12, weight: item.level == 0 ? .semibold : .regular))
                                            .lineLimit(1)
                                        
                                        Spacer()
                                        
                                        // Page indicator
                                        Text("p. \(item.pageNumber)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.05))
                                            .clipShape(RoundedRectangle(cornerRadius: 3))
                                    }
                                    .padding(.vertical, 2)
                                    .padding(.horizontal, 6)
                                }
                            }
                            .padding(8)
                        }
                        .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                    }
                }
                .padding(14)
                .frame(minWidth: 320, idealWidth: 440)
            }
            .frame(maxHeight: .infinity)
            
            Divider()
            
            // MARK: - Footer Actions
            HStack(spacing: 12) {
                Button("Cancel") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
                
                Spacer()
                
                if currentItemCount > 0 && !parsedItems.isEmpty {
                    Button("Append (\(parsedItems.count) headings)") {
                        onApply(parsedItems, false)
                        isPresented = false
                    }
                    .buttonStyle(.bordered)
                }
                
                Button(currentItemCount > 0 ? "Replace All (\(parsedItems.count) headings)" : "Apply (\(parsedItems.count) headings)") {
                    onApply(parsedItems, true)
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(parsedItems.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 520, idealHeight: 580)
    }
    
    private func levelLabel(for level: Int) -> String {
        switch level {
        case 0: return "H1"
        case 1: return "H2"
        case 2: return "H3"
        default: return "H4"
        }
    }
    
    private func levelBadgeColor(for level: Int) -> Color {
        switch level {
        case 0: return Color.accentColor
        case 1: return Color.purple
        case 2: return Color.orange
        default: return Color.teal
        }
    }
}
