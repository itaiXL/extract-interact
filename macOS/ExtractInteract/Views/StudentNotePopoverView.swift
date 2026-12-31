//
//  StudentNotePopoverView.swift
//  ExtractInteract
//
//  Interactive pop-out card for reading and editing student annotations and sticky notes.
//  Matching Apple Preview.app note pop-outs with modern macOS Liquid glass styling.
//

import SwiftUI
import AppKit
import PDFKit

public struct StudentNotePopoverView: View {
    @Binding public var record: StudentAnnotationRecord?
    public var onColorChanged: ((StudentHighlightColor) -> Void)?
    public var onTextChanged: ((String) -> Void)?
    public var onFormattingChanged: ((_ textColor: NSColor?, _ fontSize: CGFloat?, _ isBold: Bool?, _ isItalic: Bool?, _ alignment: NSTextAlignment?, _ hasBackground: Bool?) -> Void)?
    public var onDelete: (() -> Void)?
    public var onClose: (() -> Void)?
    
    @State private var localText: String = ""
    @State private var lastSyncedText: String = ""
    @State private var fontSize: CGFloat = 14.0
    @State private var isBold: Bool = false
    @State private var isItalic: Bool = false
    @State private var textAlignment: NSTextAlignment = .left
    @State private var hasBackground: Bool = false
    @State private var customColor: Color = .primary
    @FocusState private var isEditorFocused: Bool
    
    // Preset high-contrast text colors for slides
    private let textColors: [(name: String, color: Color, nsColor: NSColor)] = [
        ("Auto", .primary, NSColor.labelColor),
        ("Black", Color(white: 0.1), NSColor.black),
        ("White", Color(white: 0.95), NSColor.white),
        ("Red", Color(nsColor: .systemRed), NSColor.systemRed),
        ("Blue", Color(nsColor: .systemBlue), NSColor.systemBlue),
        ("Green", Color(nsColor: .systemGreen), NSColor.systemGreen),
        ("Orange", Color(nsColor: .systemOrange), NSColor.systemOrange),
        ("Purple", Color(nsColor: .systemPurple), NSColor.systemPurple)
    ]
    
    public init(
        record: Binding<StudentAnnotationRecord?>,
        onColorChanged: ((StudentHighlightColor) -> Void)? = nil,
        onTextChanged: ((String) -> Void)? = nil,
        onFormattingChanged: ((_ textColor: NSColor?, _ fontSize: CGFloat?, _ isBold: Bool?, _ isItalic: Bool?, _ alignment: NSTextAlignment?, _ hasBackground: Bool?) -> Void)? = nil,
        onDelete: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self._record = record
        self.onColorChanged = onColorChanged
        self.onTextChanged = onTextChanged
        self.onFormattingChanged = onFormattingChanged
        self.onDelete = onDelete
        self.onClose = onClose
    }
    
    public var body: some View {
        if let current = record {
            VStack(alignment: .leading, spacing: 10) {
                // Header: Type + Slide Number + Close
                HStack(spacing: 8) {
                    Image(systemName: current.style.iconName)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(current.color.swiftUIColor)
                    
                    Text("\(current.style.rawValue) • Slide \(current.pageIndex + 1)")
                        .font(.system(size: 12, weight: .semibold))
                    
                    Spacer()
                    
                    // If sticky note or highlight, show highlight color pills in header
                    if current.style != .freeText && current.style != .ink && current.style != .shape {
                        HStack(spacing: 4) {
                            ForEach(StudentHighlightColor.allCases) { c in
                                Button {
                                    record?.color = c
                                    onColorChanged?(c)
                                } label: {
                                    Circle()
                                        .fill(c.swiftUIColor)
                                        .frame(width: 14, height: 14)
                                        .overlay(
                                            Circle()
                                                .stroke(Color.primary.opacity(current.color == c ? 0.9 : 0.2), lineWidth: current.color == c ? 2 : 1)
                                        )
                                        .scaleEffect(current.color == c ? 1.15 : 1.0)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Set note color to \(c.rawValue)")
                                .accessibilityAddTraits(current.color == c ? .isSelected : [])
                                .help("Set color to \(c.rawValue)")
                            }
                        }
                    }
                    
                    // Close button
                    Button {
                        close()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close note")
                    .help("Close Pop-out Note [Esc]")
                }
                
                // Text Box Native Typography & Formatting Toolbar
                if current.style == .freeText {
                    VStack(alignment: .leading, spacing: 6) {
                        // Color row
                        HStack(spacing: 5) {
                            Text("COLOR")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                            
                            Spacer()
                            
                            ForEach(textColors, id: \.name) { item in
                                Button {
                                    customColor = item.color
                                    onFormattingChanged?(item.nsColor, nil, nil, nil, nil, nil)
                                } label: {
                                    Circle()
                                        .fill(item.color)
                                        .frame(width: 13, height: 13)
                                        .overlay(
                                            Circle()
                                                .stroke(Color.primary.opacity(0.3), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help("Text Color: \(item.name)")
                            }
                            
                            ColorPicker("", selection: $customColor, supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 18, height: 18)
                                .onChange(of: customColor) { _, newColor in
                                    let nsColor = NSColor(newColor)
                                    onFormattingChanged?(nsColor, nil, nil, nil, nil, nil)
                                }
                                .help("Custom Text Color")
                        }
                        
                        // Font Size, Bold/Italic, Alignment, Background Pill
                        HStack(spacing: 6) {
                            // Size stepper
                            HStack(spacing: 2) {
                                Button {
                                    let newSize = max(10, fontSize - 1)
                                    fontSize = newSize
                                    onFormattingChanged?(nil, newSize, nil, nil, nil, nil)
                                } label: {
                                    Image(systemName: "minus")
                                        .font(.system(size: 9, weight: .bold))
                                        .frame(width: 16, height: 18)
                                }
                                .buttonStyle(.borderless)
                                .disabled(fontSize <= 10)
                                
                                Text("\(Int(fontSize)) pt")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .frame(minWidth: 32)
                                
                                Button {
                                    let newSize = min(48, fontSize + 1)
                                    fontSize = newSize
                                    onFormattingChanged?(nil, newSize, nil, nil, nil, nil)
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 9, weight: .bold))
                                        .frame(width: 16, height: 18)
                                }
                                .buttonStyle(.borderless)
                                .disabled(fontSize >= 48)
                            }
                            .padding(.horizontal, 3)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            
                            Spacer()
                            
                            // Bold
                            Button {
                                isBold.toggle()
                                onFormattingChanged?(nil, nil, isBold, nil, nil, nil)
                            } label: {
                                Text("B")
                                    .font(.system(size: 11, weight: .black))
                                    .frame(width: 20, height: 20)
                                    .background(isBold ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06))
                                    .foregroundStyle(isBold ? Color.accentColor : Color.primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                            .help("Bold (⌘B)")
                            
                            // Italic
                            Button {
                                isItalic.toggle()
                                onFormattingChanged?(nil, nil, nil, isItalic, nil, nil)
                            } label: {
                                Text("I")
                                    .font(.system(size: 11, weight: .bold, design: .serif))
                                    .italic()
                                    .frame(width: 20, height: 20)
                                    .background(isItalic ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06))
                                    .foregroundStyle(isItalic ? Color.accentColor : Color.primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                            .help("Italic (⌘I)")
                            
                            Divider().frame(height: 14)
                            
                            // Alignment Buttons
                            HStack(spacing: 1) {
                                Button {
                                    textAlignment = .left
                                    onFormattingChanged?(nil, nil, nil, nil, .left, nil)
                                } label: {
                                    Image(systemName: "text.alignleft")
                                        .font(.system(size: 10))
                                        .frame(width: 18, height: 18)
                                        .background(textAlignment == .left ? Color.accentColor.opacity(0.25) : Color.clear)
                                        .foregroundStyle(textAlignment == .left ? Color.accentColor : Color.primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                                .buttonStyle(.plain)
                                .help("Align Left")
                                
                                Button {
                                    textAlignment = .center
                                    onFormattingChanged?(nil, nil, nil, nil, .center, nil)
                                } label: {
                                    Image(systemName: "text.aligncenter")
                                        .font(.system(size: 10))
                                        .frame(width: 18, height: 18)
                                        .background(textAlignment == .center ? Color.accentColor.opacity(0.25) : Color.clear)
                                        .foregroundStyle(textAlignment == .center ? Color.accentColor : Color.primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                                .buttonStyle(.plain)
                                .help("Align Center")
                                
                                Button {
                                    textAlignment = .right
                                    onFormattingChanged?(nil, nil, nil, nil, .right, nil)
                                } label: {
                                    Image(systemName: "text.alignright")
                                        .font(.system(size: 10))
                                        .frame(width: 18, height: 18)
                                        .background(textAlignment == .right ? Color.accentColor.opacity(0.25) : Color.clear)
                                        .foregroundStyle(textAlignment == .right ? Color.accentColor : Color.primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                                .buttonStyle(.plain)
                                .help("Align Right")
                            }
                            .padding(2)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            
                            Divider().frame(height: 14)
                            
                            // Background Card Toggle
                            Button {
                                hasBackground.toggle()
                                onFormattingChanged?(nil, nil, nil, nil, nil, hasBackground)
                            } label: {
                                Image(systemName: hasBackground ? "rectangle.fill" : "rectangle")
                                    .font(.system(size: 11))
                                    .frame(width: 20, height: 20)
                                    .background(hasBackground ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06))
                                    .foregroundStyle(hasBackground ? Color.accentColor : Color.primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                            .help("Toggle Card Background Fill & Border")
                        }
                    }
                    .padding(8)
                    .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                
                // If it's a highlight with quoted text, show quote box
                if !current.selectedText.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("HIGHLIGHTED PASSAGE")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                        
                        Text(current.selectedText)
                            .font(.system(size: 11, design: .serif))
                            .lineLimit(4)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(current.color.swiftUIColor.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(current.color.swiftUIColor.opacity(0.3), lineWidth: 1)
                            )
                    }
                }
                
                // Student note / FreeText editor
                VStack(alignment: .leading, spacing: 3) {
                    Text(current.style == .freeText ? "TEXT CONTENT" : (current.style == .ink || current.style == .shape ? "ANNOTATION DETAILS" : "STUDENT NOTE"))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                    
                    TextEditor(text: $localText)
                        .focused($isEditorFocused)
                        .accessibilityLabel("Note text")
                        .font(.system(size: 12))
                        .frame(minHeight: current.style == .freeText ? 70 : 80, maxHeight: 150)
                        .padding(4)
                        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                        .onChange(of: localText) { _, newText in
                            if newText != lastSyncedText {
                                lastSyncedText = newText
                                record?.noteText = newText
                                onTextChanged?(newText)
                            }
                        }
                }
                
                // Bottom Toolbar: Delete + Copy + Done
                HStack {
                    Button(role: .destructive) {
                        onDelete?()
                        close()
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("Delete this annotation")
                    
                    Spacer()
                    
                    Button {
                        let textToCopy = localText.isEmpty ? current.selectedText : localText
                        let pb = NativePDFExtractor.activePasteboard
                        pb.clearContents()
                        pb.setString(textToCopy, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Copy note text to clipboard")
                    
                    Button("Done") {
                        close()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .frame(width: 320)
            .background(.ultraThinMaterial)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.15), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
            .onAppear {
                syncFromAnnotation()
                isEditorFocused = true
            }
            .onChange(of: current.id) { _, _ in
                syncFromAnnotation()
            }
        }
    }
    
    private func syncFromAnnotation() {
        guard let current = record else { return }
        localText = current.noteText
        lastSyncedText = current.noteText
        if current.style == .freeText, let ann = current.annotation {
            if let font = ann.font {
                fontSize = font.pointSize
                let traits = NSFontManager.shared.traits(of: font)
                isBold = traits.contains(.boldFontMask)
                isItalic = traits.contains(.italicFontMask)
            } else {
                fontSize = 14.0
                isBold = false
                isItalic = false
            }
            textAlignment = ann.alignment
            hasBackground = NativeFreeTextAnnotation.backgroundFill(of: ann).alphaComponent > 0.05
            if let fc = ann.fontColor {
                customColor = Color(nsColor: fc)
            } else {
                customColor = .primary
            }
        }
    }
    
    private func close() {
        isEditorFocused = false
        record = nil
        onClose?()
    }
}
