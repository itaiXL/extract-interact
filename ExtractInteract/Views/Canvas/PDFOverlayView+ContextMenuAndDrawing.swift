import SwiftUI
import AppKit
import ObjectiveC
import PDFKit
import QuartzCore
import UniformTypeIdentifiers

extension PDFOverlayView {

    // MARK: - Context Menu
    /// A right-click identifies its own target, independently of the Edit menu selection.
    /// Validate the attached page or current selection again when AppKit opens a submenu.
    func validateCanvasMenuItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let command = item as? NSMenuItem, command.target === self,
              let action = command.action, let document = pdfView?.document else { return false }
        let payload = command.representedObject
        switch action {
        case #selector(contextMenuUpscaleFigure(_:)):
            guard let (figure, page, scale) = payload as? (Hotspot, PDFPage, CGFloat) else { return false }
            return page.document === document && figure.kind == .image && (scale == 2 || scale == 4)
        case #selector(contextMenuToggleUpscaleSharpening(_:)), #selector(contextMenuStartSnip(_:)):
            return true
        case #selector(contextMenuCopyHotspot(_:)), #selector(contextMenuCopyRetinaCrop(_:)),
             #selector(contextMenuCopyRawXObject(_:)), #selector(contextMenuDetachFigureForEditing(_:)),
             #selector(contextMenuDuplicateFigure(_:)), #selector(contextMenuMakeBackgroundTransparent(_:)),
             #selector(contextMenuBringFigureToFront(_:)), #selector(contextMenuBringFigureForward(_:)),
             #selector(contextMenuSendFigureBackward(_:)), #selector(contextMenuSendFigureToBack(_:)),
             #selector(contextMenuCutFigure(_:)), #selector(contextMenuDeleteFigureFromSlide(_:)),
             #selector(contextMenuRunOCR(_:)), #selector(contextMenuAddToShelf(_:)),
             #selector(contextMenuQuickLookFigure(_:)), #selector(contextMenuEditTextHotspotInPlace(_:)):
            guard let (_, page) = payload as? (Hotspot, PDFPage) else { return false }
            return page.document === document
        case #selector(contextMenuCopyFullSlide(_:)), #selector(contextMenuCopySlideText(_:)):
            return (payload as? PDFPage)?.document === document
        case #selector(contextMenuAddStickyNoteHere(_:)), #selector(contextMenuPasteImageHere(_:)):
            guard let (page, _) = payload as? (PDFPage, CGPoint), page.document === document else { return false }
            return action != #selector(contextMenuPasteImageHere(_:)) || NativePDFExtractor.shared.canPasteImage()
        case #selector(contextMenuEditAnnotation(_:)), #selector(contextMenuDeleteAnnotation(_:)):
            guard let (annotation, page) = payload as? (PDFAnnotation, PDFPage) else { return false }
            return page.document === document && annotation.page === page
        case #selector(contextMenuChangeAnnotationColor(_:)):
            guard let (annotation, _) = payload as? (PDFAnnotation, StudentHighlightColor) else { return false }
            return annotation.page?.document === document
        case #selector(contextMenuCleanStrayInkDots(_:)):
            guard let (page, marks) = payload as? (PDFPage, [PDFAnnotation]) else { return false }
            return page.document === document && !marks.isEmpty && marks.allSatisfy { $0.page === page }
        case #selector(contextMenuHighlightCurrentSelection(_:)), #selector(contextMenuHighlightSelectionWithColor(_:)),
             #selector(contextMenuUnderlineCurrentSelection(_:)), #selector(contextMenuStrikeCurrentSelection(_:)),
             #selector(contextMenuAddNoteToCurrentSelection(_:)), #selector(contextMenuEditSelectedTextInPlace(_:)),
             #selector(contextMenuCopySelectedText(_:)):
            // The menu builder already checked the text. Avoid extracting it again for each color.
            return pdfView?.currentSelection?.pages.first?.document === document
        default:
            return false
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let loc = self.convert(event.locationInWindow, from: nil)
        let resolvedHotspot = hotspot(at: loc) ?? imageLayerItem(at: loc).map {
            ($0.item.hotspotRepresentation(on: $0.page, pageIndex: $0.pageIndex), $0.page)
        }
        guard let (hotspot, page) = resolvedHotspot else {
            // Check if right-clicked on an active PDF slide background
            guard let pdfView = pdfView else { return super.menu(for: event) }
            let viewLoc = pdfView.convert(loc, from: self)
            guard let slidePage = pdfView.page(for: viewLoc, nearest: false) else {
                return super.menu(for: event)
            }
            let pagePoint = pdfView.convert(viewLoc, to: slidePage)

            // 1. Check if clicked directly on an existing annotation
            let foundAnn = annotation(at: loc) ?? (slidePage.annotation(at: pagePoint).map { ($0, slidePage) })
            if let (ann, targetSlidePage) = foundAnn {
                let annMenu = NSMenu(title: "Annotation Actions")

                let editItem = NSMenuItem(title: "Open Note Pop-out", action: #selector(contextMenuEditAnnotation(_:)), keyEquivalent: "")
                editItem.representedObject = (ann, targetSlidePage)
                editItem.target = self
                annMenu.addItem(editItem)

                let colorSubmenu = NSMenu(title: "Change Color")
                for c in StudentHighlightColor.allCases {
                    let cItem = NSMenuItem(title: c.rawValue, action: #selector(contextMenuChangeAnnotationColor(_:)), keyEquivalent: "")
                    cItem.representedObject = (ann, c)
                    cItem.target = self
                    colorSubmenu.addItem(cItem)
                }
                let colorItem = NSMenuItem(title: "Change Color", action: nil, keyEquivalent: "")
                colorItem.submenu = colorSubmenu
                annMenu.addItem(colorItem)

                annMenu.addItem(NSMenuItem.separator())

                let deleteItem = NSMenuItem(title: "Delete Annotation", action: #selector(contextMenuDeleteAnnotation(_:)), keyEquivalent: "")
                deleteItem.representedObject = (ann, targetSlidePage)
                deleteItem.target = self
                annMenu.addItem(deleteItem)

                return annMenu
            }

            // 2. Check if text is currently selected
            if let currentSel = pdfView.currentSelection,
               let str = currentSel.string,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let selMenu = NSMenu(title: "Text Selection")

                let hlItem = NSMenuItem(title: "Highlight Selection (\(pdfView.activeHighlightColor.rawValue))", action: #selector(contextMenuHighlightCurrentSelection(_:)), keyEquivalent: "h")
                hlItem.target = self
                selMenu.addItem(hlItem)

                let colorSubmenu = NSMenu(title: "Highlight As")
                for c in StudentHighlightColor.allCases {
                    let cItem = NSMenuItem(title: c.rawValue, action: #selector(contextMenuHighlightSelectionWithColor(_:)), keyEquivalent: "")
                    cItem.representedObject = c
                    cItem.target = self
                    colorSubmenu.addItem(cItem)
                }
                let hlColorItem = NSMenuItem(title: "Highlight As…", action: nil, keyEquivalent: "")
                hlColorItem.submenu = colorSubmenu
                selMenu.addItem(hlColorItem)

                let underlineItem = NSMenuItem(title: "Underline", action: #selector(contextMenuUnderlineCurrentSelection(_:)), keyEquivalent: "u")
                underlineItem.target = self
                selMenu.addItem(underlineItem)

                let strikeItem = NSMenuItem(title: "Strikethrough", action: #selector(contextMenuStrikeCurrentSelection(_:)), keyEquivalent: "")
                strikeItem.target = self
                selMenu.addItem(strikeItem)

                let addNoteItem = NSMenuItem(title: "Add Note to Selection…", action: #selector(contextMenuAddNoteToCurrentSelection(_:)), keyEquivalent: "n")
                addNoteItem.target = self
                selMenu.addItem(addNoteItem)

                let editInPlaceItem = NSMenuItem(title: "Edit Selected Text on Slide…", action: #selector(contextMenuEditSelectedTextInPlace(_:)), keyEquivalent: "")
                editInPlaceItem.target = self
                selMenu.addItem(editInPlaceItem)

                selMenu.addItem(NSMenuItem.separator())

                let copyItem = NSMenuItem(title: "Copy Selected Text", action: #selector(contextMenuCopySelectedText(_:)), keyEquivalent: "c")
                copyItem.target = self
                selMenu.addItem(copyItem)

                return selMenu
            }

            // 3. Fall back to Slide Actions menu
            let slideMenu = NSMenu(title: "Slide Actions")

            let addNoteHereItem = NSMenuItem(title: "Add Sticky Note Here", action: #selector(contextMenuAddStickyNoteHere(_:)), keyEquivalent: "n")
            addNoteHereItem.representedObject = (slidePage, pagePoint)
            addNoteHereItem.target = self
            slideMenu.addItem(addNoteHereItem)

            if NativePDFExtractor.shared.canPasteImage() {
                let pasteImgItem = NSMenuItem(title: "Paste Image Here", action: #selector(contextMenuPasteImageHere(_:)), keyEquivalent: "v")
                pasteImgItem.representedObject = (slidePage, pagePoint)
                pasteImgItem.target = self
                slideMenu.addItem(pasteImgItem)
            }

            slideMenu.addItem(NSMenuItem.separator())

            // Option to clean up stray ink dots / accidental presenter marks (< 10pt)
            let strayInk = slidePage.annotations.filter { ann in
                let isInkOrShape = ann.type == "Ink" || ann.type == "Circle" || ann.type == "Square" || ann.type == "Line"
                let isTiny = ann.bounds.width < 10.0 || ann.bounds.height < 10.0
                return isInkOrShape && isTiny
            }
            if !strayInk.isEmpty {
                let cleanItem = NSMenuItem(
                    title: "Clean Up Stray Ink Dots on Slide (\(strayInk.count))",
                    action: #selector(contextMenuCleanStrayInkDots(_:)),
                    keyEquivalent: ""
                )
                cleanItem.representedObject = (slidePage, strayInk)
                cleanItem.target = self
                slideMenu.addItem(cleanItem)
                slideMenu.addItem(NSMenuItem.separator())
            }

            let copySlideItem = NSMenuItem(title: "Copy Full Slide (3× Retina)", action: #selector(contextMenuCopyFullSlide(_:)), keyEquivalent: "c")
            copySlideItem.keyEquivalentModifierMask = [.command, .shift]
            copySlideItem.representedObject = slidePage
            copySlideItem.target = self
            slideMenu.addItem(copySlideItem)

            let copyTextItem = NSMenuItem(title: "Copy All Slide Text", action: #selector(contextMenuCopySlideText(_:)), keyEquivalent: "c")
            copyTextItem.keyEquivalentModifierMask = [.command, .option]
            copyTextItem.representedObject = slidePage
            copyTextItem.target = self
            slideMenu.addItem(copyTextItem)

            slideMenu.addItem(NSMenuItem.separator())

            let snipItem = NSMenuItem(title: "Start HD Snip Selection", action: #selector(contextMenuStartSnip(_:)), keyEquivalent: "s")
            snipItem.keyEquivalentModifierMask = []
            snipItem.target = self
            slideMenu.addItem(snipItem)

            return slideMenu
        }

        let menu = NSMenu(title: "Visual Asset Actions")

        if hotspot.kind == .image {
            // Which tier this figure will be served from, stated up front. It is otherwise
            // invisible, and it is the difference between the file's own pixels and a photograph
            // of the page.
            let report = NativePDFExtractor.shared.sourceReport(for: hotspot, on: page)
            let edited = page.document.flatMap { doc in
                PDFImageLayerStore.store(for: doc)?.existingItem(for: hotspot, on: doc.index(for: page))
            }?.isModifiedFromBaseline == true
            let sourceItem = NSMenuItem(title: "Source: \(edited ? "Edited figure" : report.label)", action: nil, keyEquivalent: "")
            sourceItem.isEnabled = false
            menu.addItem(sourceItem)
            menu.addItem(NSMenuItem.separator())

            let bestQualityItem = NSMenuItem(title: "Copy Figure (Best Quality)", action: #selector(contextMenuCopyHotspot(_:)), keyEquivalent: "c")
            bestQualityItem.representedObject = (hotspot, page)
            bestQualityItem.target = self
            menu.addItem(bestQualityItem)

            let retinaCropItem = NSMenuItem(title: "Copy Figure with Slide Arrows/Labels (3× Crop)", action: #selector(contextMenuCopyRetinaCrop(_:)), keyEquivalent: "")
            retinaCropItem.representedObject = (hotspot, page)
            retinaCropItem.target = self
            menu.addItem(retinaCropItem)

            if report.tier == .authentic && !edited {
                let rawItem = NSMenuItem(title: "Copy Full Embedded Image (Includes Hidden Crop)", action: #selector(contextMenuCopyRawXObject(_:)), keyEquivalent: "")
                rawItem.representedObject = (hotspot, page)
                rawItem.target = self
                menu.addItem(rawItem)
            }

            menu.addItem(NSMenuItem.separator())

            // Upscaling. Vectors and text are re-rendered from the PDF, which is exact at any
            // size; true raster is interpolated from its own embedded pixels. Sharpening is off
            // unless asked for, because on the hard black lines of a diagram it produces halos
            // exactly where they are most visible.
            let upscaleMenu = NSMenu(title: "Upscale & Copy")
            for factor in [2, 4] {
                let item = NSMenuItem(
                    title: "\(factor)× — \(report.tier == .vector && !edited ? "render vector" : "enlarge figure")",
                    action: #selector(contextMenuUpscaleFigure(_:)),
                    keyEquivalent: ""
                )
                item.representedObject = (hotspot, page, CGFloat(factor))
                item.target = self
                upscaleMenu.addItem(item)
            }
            upscaleMenu.addItem(NSMenuItem.separator())
            let sharpenItem = NSMenuItem(
                title: "Subtle Sharpening (photos only)",
                action: #selector(contextMenuToggleUpscaleSharpening(_:)),
                keyEquivalent: ""
            )
            sharpenItem.state = Self.upscaleSharpeningEnabled ? .on : .off
            sharpenItem.target = self
            upscaleMenu.addItem(sharpenItem)

            let upscaleItem = NSMenuItem(title: "Upscale & Copy", action: nil, keyEquivalent: "")
            upscaleItem.submenu = upscaleMenu
            menu.addItem(upscaleItem)

            menu.addItem(NSMenuItem.separator())

            let moveEditItem = NSMenuItem(title: "Move / Resize Figure on Slide", action: #selector(contextMenuDetachFigureForEditing(_:)), keyEquivalent: "")
            moveEditItem.representedObject = (hotspot, page)
            moveEditItem.target = self
            menu.addItem(moveEditItem)

            let duplicateFigureItem = NSMenuItem(title: "Duplicate Figure on Slide", action: #selector(contextMenuDuplicateFigure(_:)), keyEquivalent: "d")
            duplicateFigureItem.representedObject = (hotspot, page)
            duplicateFigureItem.target = self
            menu.addItem(duplicateFigureItem)

            let transparentBgItem = NSMenuItem(title: "Make Background Transparent", action: #selector(contextMenuMakeBackgroundTransparent(_:)), keyEquivalent: "")
            transparentBgItem.representedObject = (hotspot, page)
            transparentBgItem.target = self
            menu.addItem(transparentBgItem)

            let arrangeSubmenu = NSMenu(title: "Arrange")
            let frontItem = NSMenuItem(title: "Bring to Front", action: #selector(contextMenuBringFigureToFront(_:)), keyEquivalent: "]")
            frontItem.keyEquivalentModifierMask = [.command, .option, .shift]
            frontItem.representedObject = (hotspot, page)
            frontItem.target = self
            arrangeSubmenu.addItem(frontItem)

            let forwardItem = NSMenuItem(title: "Bring Forward", action: #selector(contextMenuBringFigureForward(_:)), keyEquivalent: "]")
            forwardItem.keyEquivalentModifierMask = [.command, .option]
            forwardItem.representedObject = (hotspot, page)
            forwardItem.target = self
            arrangeSubmenu.addItem(forwardItem)

            let backwardItem = NSMenuItem(title: "Send Backward", action: #selector(contextMenuSendFigureBackward(_:)), keyEquivalent: "[")
            backwardItem.keyEquivalentModifierMask = [.command, .option]
            backwardItem.representedObject = (hotspot, page)
            backwardItem.target = self
            arrangeSubmenu.addItem(backwardItem)

            let backItem = NSMenuItem(title: "Send to Back", action: #selector(contextMenuSendFigureToBack(_:)), keyEquivalent: "[")
            backItem.keyEquivalentModifierMask = [.command, .option, .shift]
            backItem.representedObject = (hotspot, page)
            backItem.target = self
            arrangeSubmenu.addItem(backItem)

            let arrangeItem = NSMenuItem(title: "Arrange Layer", action: nil, keyEquivalent: "")
            arrangeItem.submenu = arrangeSubmenu
            menu.addItem(arrangeItem)

            let cutFigureItem = NSMenuItem(title: "Cut Figure", action: #selector(contextMenuCutFigure(_:)), keyEquivalent: "x")
            cutFigureItem.representedObject = (hotspot, page)
            cutFigureItem.target = self
            menu.addItem(cutFigureItem)

            let deleteFigureItem = NSMenuItem(title: "Delete Figure from Slide", action: #selector(contextMenuDeleteFigureFromSlide(_:)), keyEquivalent: "")
            deleteFigureItem.representedObject = (hotspot, page)
            deleteFigureItem.target = self
            menu.addItem(deleteFigureItem)

            menu.addItem(NSMenuItem.separator())

            let ocrItem = NSMenuItem(title: "Recognize Text with Vision OCR", action: #selector(contextMenuRunOCR(_:)), keyEquivalent: "o")
            ocrItem.keyEquivalentModifierMask = [.command, .option]
            ocrItem.representedObject = (hotspot, page)
            ocrItem.target = self
            menu.addItem(ocrItem)

            menu.addItem(NSMenuItem.separator())
            let shelfItem = NSMenuItem(title: "Add Figure to Shelf", action: #selector(contextMenuAddToShelf(_:)), keyEquivalent: "")
            shelfItem.representedObject = (hotspot, page)
            shelfItem.target = self
            menu.addItem(shelfItem)
            let quickLookItem = NSMenuItem(title: "Quick Look Figure", action: #selector(contextMenuQuickLookFigure(_:)), keyEquivalent: "")
            quickLookItem.representedObject = (hotspot, page)
            quickLookItem.target = self
            menu.addItem(quickLookItem)
        } else {
            let editTextItem = NSMenuItem(title: "Edit Text on Slide…", action: #selector(contextMenuEditTextHotspotInPlace(_:)), keyEquivalent: "")
            editTextItem.representedObject = (hotspot, page)
            editTextItem.target = self
            menu.addItem(editTextItem)

            menu.addItem(NSMenuItem.separator())

            let copyTextItem = NSMenuItem(title: "Copy Text Block", action: #selector(contextMenuCopyHotspot(_:)), keyEquivalent: "c")
            copyTextItem.representedObject = (hotspot, page)
            copyTextItem.target = self
            menu.addItem(copyTextItem)
        }

        return menu
    }

    // MARK: - Upscaling

    /// Whether the optional mild sharpening is on. Off by default, and remembered.
    static var upscaleSharpeningEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "ExtractInteract.UpscaleSharpening") }
        set { UserDefaults.standard.set(newValue, forKey: "ExtractInteract.UpscaleSharpening") }
    }

    @objc private func contextMenuToggleUpscaleSharpening(_ sender: NSMenuItem) {
        Self.upscaleSharpeningEnabled.toggle()
        pdfView?.onCustomToast?(
            Self.upscaleSharpeningEnabled
                ? "Subtle sharpening on — for photographs; it can halo line art"
                : "Subtle sharpening off"
        )
    }

    @objc private func contextMenuUpscaleFigure(_ sender: NSMenuItem) {
        guard let (hotspot, page, scale) = sender.representedObject as? (Hotspot, PDFPage, CGFloat),
              let pdfView = pdfView else { return }

        let pageBounds = page.bounds(for: pdfView.displayBox)
        let rect = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
        let sharpening: PDFImageUpscaler.Sharpening? =
            Self.upscaleSharpeningEnabled ? .subtle : nil

        let item = page.document.flatMap { doc in
            PDFImageLayerStore.store(for: doc)?.existingItem(for: hotspot, on: doc.index(for: page))
        }
        let renderVector = hotspot.isVectorGraphic && item?.isModifiedFromBaseline != true
        let result: PDFImageUpscaler.Result?
        if renderVector {
            result = PDFImageUpscaler.upscale(region: rect, on: page, scale: scale)
        } else if let source = pdfView.image(for: hotspot, on: page) {
            result = PDFImageUpscaler.enlargeFigure(source, scale: scale, sharpening: sharpening)
        } else {
            result = nil
        }
        guard let result, let pixels = result.image.resolvedCGImage() else {
            pdfView.onCustomToast?("Could not upscale this figure")
            return
        }
        let vector = renderVector ? figureVectorData(for: hotspot, on: page) : nil
        guard NativePDFExtractor.shared.writeImageToPasteboard(
            result.image, name: (hotspot.imageName ?? "figure") + "_upscaled",
            vectorPDFData: vector, isVectorSource: vector != nil, pdfPointSize: rect.size
        ) else {
            pdfView.onCustomToast?("Could not copy this figure")
            return
        }
        let how: String
        switch result.method {
        case .vectorReRender: how = vector != nil ? "vector PDF and pixels" : "page render"
        case .lanczos(let sharpened): how = sharpened ? "enlarged and sharpened" : "enlarged pixels"
        case .unchanged: how = "original size at render limit"
        }
        pdfView.onCustomToast?("✓ Copied \(pixels.width)×\(pixels.height) — \(how)")
    }

    @objc private func contextMenuCopyFullSlide(_ sender: NSMenuItem) {
        if let page = sender.representedObject as? PDFPage {
            let image = NativePDFExtractor.shared.renderRetinaPage(page: page, scale: 3.0)
            guard NativePDFExtractor.shared.writeImageToPasteboard(image, name: "slide_retina_3x") else {
                pdfView?.onCustomToast?("Could not copy this slide")
                return
            }
            (pdfView?.onCustomToast ?? pdfView?.onSnipCopied)?("✓ Full slide copied at 3× Retina!")
        }
    }

    @objc private func contextMenuCopySlideText(_ sender: NSMenuItem) {
        if let page = sender.representedObject as? PDFPage, let string = page.string {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(trimmed, forType: .string)
                (pdfView?.onCustomToast ?? pdfView?.onSnipCopied)?("✓ Slide text copied to clipboard!")
            }
        }
    }

    @objc private func contextMenuStartSnip(_ sender: NSMenuItem) {
        pdfView?.isSnipModeActive = true
        self.repaintWithHotspots()
    }

    @objc private func contextMenuCopyRetinaCrop(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            guard let pdfView = pdfView else { return }
            guard let img = pdfView.image(for: hotspot, on: page, forceRetinaCrop: true),
                  NativePDFExtractor.shared.writeImageToPasteboard(img, name: (hotspot.imageName ?? "figure") + "_retina_crop") else {
                pdfView.onCustomToast?("Could not copy the page crop")
                return
            }
            pdfView.copiedHotspotId = hotspot.id
            self.repaintWithHotspots()
            (pdfView.onCustomToast ?? pdfView.onSnipCopied)?("✓ Figure with slide arrows & labels copied (3× Retina)!")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                if self?.pdfView?.copiedHotspotId == hotspot.id {
                    self?.pdfView?.copiedHotspotId = nil
                    self?.repaintWithHotspots()
                }
            }
        }
    }

    @objc private func contextMenuCopyRawXObject(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            guard let pdfView = pdfView else { return }
            guard let img = NativePDFExtractor.shared.extractRawNativeXObject(for: hotspot, on: page),
                  NativePDFExtractor.shared.writeImageToPasteboard(img, name: (hotspot.imageName ?? "figure") + "_raw") else {
                pdfView.onCustomToast?("No matching embedded image could be copied")
                return
            }
            pdfView.copiedHotspotId = hotspot.id
            self.repaintWithHotspots()
            (pdfView.onCustomToast ?? pdfView.onSnipCopied)?("✓ Raw uncropped container image (XObject) copied!")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                if self?.pdfView?.copiedHotspotId == hotspot.id {
                    self?.pdfView?.copiedHotspotId = nil
                    self?.repaintWithHotspots()
                }
            }
        }
    }

    @objc private func contextMenuCopyHotspot(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            triggerHotspotCopy(hotspot, on: page)
        }
    }

    @objc private func contextMenuAddToShelf(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            pdfView?.onFigureCommand?(.addToShelf, hotspot, page)
        }
    }

    @objc private func contextMenuQuickLookFigure(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            pdfView?.onFigureCommand?(.quickLook, hotspot, page)
        }
    }

    @objc private func contextMenuDetachFigureForEditing(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            if selectAndPrepareImageHotspot(hotspot, on: page) != nil {
                pdfView?.onCustomToast?("✓ Figure ready to move or resize — drag handles or press ⌫ Delete")
            }
        }
    }

    func prepareContextMenuFigureSelection(_ sender: NSMenuItem) -> Bool {
        guard let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) else { return false }
        if selectedImageItemID != hotspot.id || selectedImagePage !== page {
            return selectAndPrepareImageHotspot(hotspot, on: page) != nil
        }
        return true
    }

    @objc private func contextMenuMakeBackgroundTransparent(_ sender: NSMenuItem) {
        guard prepareContextMenuFigureSelection(sender) else { return }
        _ = makeSelectedFigureBackgroundTransparent()
    }

    @objc private func contextMenuBringFigureForward(_ sender: NSMenuItem) {
        guard prepareContextMenuFigureSelection(sender) else { return }
        _ = bringSelectedFigureForward()
    }

    @objc private func contextMenuSendFigureBackward(_ sender: NSMenuItem) {
        guard prepareContextMenuFigureSelection(sender) else { return }
        _ = sendSelectedFigureBackward()
    }

    @objc private func contextMenuBringFigureToFront(_ sender: NSMenuItem) {
        guard prepareContextMenuFigureSelection(sender) else { return }
        _ = bringSelectedFigureToFront()
    }

    @objc private func contextMenuSendFigureToBack(_ sender: NSMenuItem) {
        guard prepareContextMenuFigureSelection(sender) else { return }
        _ = sendSelectedFigureToBack()
    }

    internal func deleteFigureHotspot(_ hotspot: Hotspot, on page: PDFPage, undoManager: UndoManager?) {
        if pendingCommitSprite?.itemID == hotspot.id {
            pendingCommitSprite = nil
            liveImageDragRect = nil
            liveImagePreviewItem = nil
            syncHardwareDragLayers()
        }
        if let doc = pdfView?.document {
            PDFImageLayerStore.configureDocument(doc).deleteItemOrHotspot(
                hotspot: hotspot,
                on: page,
                undoManager: undoManager
            )
            let pIdx = doc.index(for: page)
            if pIdx != NSNotFound {
                pdfView?.invalidateRenderedPage(at: pIdx)
            }
        }
        if selectedImageItemID == hotspot.id {
            clearImageSelection()
        }
        if multiSelectedHotspots.contains(where: { $0.hotspot.id == hotspot.id }) {
            multiSelectedHotspots.removeAll { $0.hotspot.id == hotspot.id }
            notifyMultiSelectionChanged()
        }
        invalidateLoupeCache()
        self.repaintWithHotspots()
    }

    @objc private func contextMenuDuplicateFigure(_ sender: NSMenuItem) {
        guard let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage),
              let pdfView = pdfView,
              let doc = pdfView.document else { return }
        let pageIdx = doc.index(for: page)
        guard pageIdx != NSNotFound else { return }
        let store = PDFImageLayerStore.configureDocument(doc)
        let existing = store.existingItem(for: hotspot, on: pageIdx)
        let targetItem: ImageLayerItem?
        if let existing {
            targetItem = existing
        } else if let img = pdfView.image(for: hotspot, on: page, forceRetinaCrop: hotspot.isVectorGraphic) {
            targetItem = store.ensureItem(for: hotspot, on: page, extractedImage: img)
        } else {
            targetItem = nil
        }
        if let item = targetItem,
           let dup = store.duplicateItem(id: item.id, onPage: pageIdx, undoManager: self.window?.undoManager) {
            selectImageLayerItem(dup, on: page)
            pdfView.invalidateRenderedPage(at: pageIdx)
            invalidateLoupeCache()
            self.repaintWithHotspots()
            pdfView.onCustomToast?("✓ Figure duplicated")
        }
    }

    @objc private func contextMenuCutFigure(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            guard triggerHotspotCopy(hotspot, on: page) else { return }
            deleteFigureHotspot(hotspot, on: page, undoManager: self.window?.undoManager)
            pdfView?.onCustomToast?("✂️ Figure cut to clipboard — press ⌘V on any slide to paste")
        }
    }

    @objc private func contextMenuDeleteFigureFromSlide(_ sender: NSMenuItem) {
        if let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage) {
            deleteFigureHotspot(hotspot, on: page, undoManager: self.window?.undoManager)
            pdfView?.onCustomToast?("✓ Figure erased from slide (⌘Z to undo)")
        }
    }

    @objc private func contextMenuPasteImageHere(_ sender: NSMenuItem) {
        if let (page, pagePoint) = sender.representedObject as? (PDFPage, NSPoint),
           pdfView?.pasteImageFromPasteboard(atPagePoint: pagePoint, onPage: page) == true {
            invalidateLoupeCache()
        }
    }

    @objc private func contextMenuRunOCR(_ sender: NSMenuItem) {
        if let (hotspot, _) = sender.representedObject as? (Hotspot, PDFPage) {
            pdfView?.onHotspotOCRRequested?(hotspot)
        }
    }

    // MARK: - Annotation & Selection Context Actions

    @objc private func contextMenuEditAnnotation(_ sender: NSMenuItem) {
        if let (ann, page) = sender.representedObject as? (PDFAnnotation, PDFPage),
           let doc = pdfView?.document {
            let pageIndex = doc.index(for: page)
            let color = StudentHighlightColor.closest(to: ann.color)
            let typeStr = ann.type ?? ""
            let style: StudentMarkupStyle
            switch typeStr {
            case "Text": style = .note
            case "FreeText": style = .freeText
            case "Underline": style = .underline
            case "StrikeOut": style = .strikeOut
            default: style = .highlight
            }
            let quoteText = page.selection(for: ann.bounds)?.string ?? ann.contents ?? ""
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: style,
                color: color,
                selectedText: quoteText.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: ann.contents ?? "",
                date: ann.modificationDate ?? Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView?.onAnnotationSelected?(record)
        }
    }

    @objc private func contextMenuChangeAnnotationColor(_ sender: NSMenuItem) {
        if let (ann, color) = sender.representedObject as? (PDFAnnotation, StudentHighlightColor) {
            PDFAnnotationEngine.shared.updateAnnotationColor(ann, color: color)
            pdfView?.forceRedrawAnnotations()
            pdfView?.onCustomToast?("✓ Color changed to \(color.rawValue)")
        }
    }

    @objc private func contextMenuDeleteAnnotation(_ sender: NSMenuItem) {
        if let (ann, page) = sender.representedObject as? (PDFAnnotation, PDFPage) {
            PDFAnnotationEngine.shared.removeAnnotation(ann, from: page, undoManager: self.window?.undoManager)
            pdfView?.forceRedrawAnnotations()
            pdfView?.onCustomToast?("✓ Annotation deleted")
        }
    }

    @objc private func contextMenuCleanStrayInkDots(_ sender: NSMenuItem) {
        if let (page, stray) = sender.representedObject as? (PDFPage, [PDFAnnotation]) {
            for ann in stray {
                PDFAnnotationEngine.shared.removeAnnotation(ann, from: page, undoManager: self.window?.undoManager)
            }
            pdfView?.forceRedrawAnnotations()
            (pdfView?.onCustomToast ?? pdfView?.onSnipCopied)?("✓ Cleaned up \(stray.count) stray ink dot(s)")
        }
    }

    @objc private func contextMenuHighlightCurrentSelection(_ sender: NSMenuItem) {
        guard let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string,
              !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage,
              let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: pdfView.activeHighlightColor,
            style: .highlight,
            undoManager: self.window?.undoManager
        ) {
            pdfView.clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: .highlight,
                color: pdfView.activeHighlightColor,
                selectedText: str.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
            pdfView.onCustomToast?("✓ Highlighted text")
        }
    }

    @objc private func contextMenuHighlightSelectionWithColor(_ sender: NSMenuItem) {
        guard let color = sender.representedObject as? StudentHighlightColor,
              let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string,
              !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage,
              let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: color,
            style: .highlight,
            undoManager: self.window?.undoManager
        ) {
            pdfView.clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: .highlight,
                color: color,
                selectedText: str.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
            pdfView.onCustomToast?("✓ Highlighted text (\(color.rawValue))")
        }
    }

    @objc private func contextMenuUnderlineCurrentSelection(_ sender: NSMenuItem) {
        guard let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string,
              !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage,
              let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: pdfView.activeHighlightColor,
            style: .underline,
            undoManager: self.window?.undoManager
        ) {
            pdfView.clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: .underline,
                color: pdfView.activeHighlightColor,
                selectedText: str.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
            pdfView.onCustomToast?("✓ Underlined text")
        }
    }

    @objc private func contextMenuStrikeCurrentSelection(_ sender: NSMenuItem) {
        guard let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string,
              !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage,
              let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: pdfView.activeHighlightColor,
            style: .strikeOut,
            undoManager: self.window?.undoManager
        ) {
            pdfView.clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: .strikeOut,
                color: pdfView.activeHighlightColor,
                selectedText: str.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
            pdfView.onCustomToast?("✓ Strikethrough applied")
        }
    }

    @objc private func contextMenuAddNoteToCurrentSelection(_ sender: NSMenuItem) {
        guard let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string,
              !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage,
              let doc = pdfView.document else { return }
        let pageIndex = doc.index(for: page)
        if let ann = PDFAnnotationEngine.shared.addHighlight(
            to: page,
            pageIndex: pageIndex,
            selection: sel,
            color: pdfView.activeHighlightColor,
            style: .highlight,
            undoManager: self.window?.undoManager
        ) {
            pdfView.clearSelection()
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: ann, on: pageIndex),
                pageIndex: pageIndex,
                style: .highlight,
                color: pdfView.activeHighlightColor,
                selectedText: str.trimmingCharacters(in: .whitespacesAndNewlines),
                noteText: "",
                date: Date(),
                rect: ann.bounds,
                annotation: ann,
                page: page
            )
            pdfView.onAnnotationSelected?(record)
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
        }
    }

    @objc private func contextMenuEditTextHotspotInPlace(_ sender: NSMenuItem) {
        guard let (hotspot, page) = sender.representedObject as? (Hotspot, PDFPage),
              let pdfView = pdfView else { return }
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let pdfRect = hotspot.pdfRect(in: pageBounds, rotation: page.rotation)
        let text = (hotspot.text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        beginInPlaceEditingOfPDFText(rect: pdfRect, text: text, on: page, clickPointInOverlay: nil)
    }

    @objc private func contextMenuEditSelectedTextInPlace(_ sender: NSMenuItem) {
        guard let pdfView = pdfView,
              let sel = pdfView.currentSelection,
              let str = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !str.isEmpty,
              let page = sel.pages.first ?? pdfView.currentPage else { return }
        // Expand sub-line selections to the full visual line(s) containing them so editing/typing
        // naturally reflows the rest of the line with zero white boxes or glyph overlap, while
        // pre-selecting the user's chosen substring ready to overtype.
        var expandedRect = CGRect.null
        var fullLineStrings: [String] = []
        var combinedSelection: PDFSelection? = nil
        let lineSelections = sel.selectionsByLine()
        for linePart in lineSelections {
            let partRect = linePart.bounds(for: page)
            guard !partRect.isEmpty else { continue }
            if let wholeLine = page.selectionForLine(at: CGPoint(x: partRect.midX, y: partRect.midY)) {
                let wr = wholeLine.bounds(for: page)
                if !wr.isEmpty {
                    expandedRect = expandedRect.isNull ? wr : expandedRect.union(wr)
                }
                if let ls = wholeLine.string?.trimmingCharacters(in: .whitespacesAndNewlines), !ls.isEmpty {
                    fullLineStrings.append(ls)
                }
                if let existing = combinedSelection {
                    existing.add(wholeLine)
                } else {
                    combinedSelection = wholeLine.copy() as? PDFSelection ?? wholeLine
                }
            } else {
                expandedRect = expandedRect.isNull ? partRect : expandedRect.union(partRect)
            }
        }
        let targetRect = expandedRect.isNull ? sel.bounds(for: page) : expandedRect
        let targetText = fullLineStrings.isEmpty ? str : fullLineStrings.joined(separator: "\n")
        guard !targetRect.isEmpty else { return }
        pdfView.clearSelection()
        beginInPlaceEditingOfPDFText(
            rect: targetRect,
            text: targetText,
            on: page,
            clickPointInOverlay: nil,
            preselectSubstring: (targetText != str) ? str : nil,
            selection: combinedSelection
        )
    }

    @objc private func contextMenuCopySelectedText(_ sender: NSMenuItem) {
        if let sel = pdfView?.currentSelection, let str = sel.string {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let pb = NativePDFExtractor.activePasteboard
                pb.clearContents()
                pb.setString(trimmed, forType: .string)
                pdfView?.onCustomToast?("✓ Selected text copied")
            }
        }
    }

    @objc private func contextMenuAddStickyNoteHere(_ sender: NSMenuItem) {
        if let (page, point) = sender.representedObject as? (PDFPage, CGPoint),
           let pdfView = pdfView,
           let doc = pdfView.document {
            let pageIndex = doc.index(for: page)
            let note = PDFAnnotationEngine.shared.addStickyNote(
                to: page,
                pageIndex: pageIndex,
                at: point,
                color: pdfView.activeHighlightColor,
                text: "",
                undoManager: self.window?.undoManager
            )
            let record = StudentAnnotationRecord(
                id: StudentAnnotationRecord.canonicalID(for: note, on: pageIndex),
                pageIndex: pageIndex,
                style: .note,
                color: pdfView.activeHighlightColor,
                selectedText: "",
                noteText: "",
                date: Date(),
                rect: note.bounds,
                annotation: note,
                page: page
            )
            pdfView.onAnnotationSelected?(record)
            pdfView.onAnnotationAdded?(record)
            pdfView.forceRedrawAnnotations()
        }
    }

    // MARK: - Drawing (Overlays, Hotspots across ALL visible pages)
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let pdfView = pdfView else { return }

        // 1. Draw Active Snip Rectangle
        let viewport = visibleDocumentViewport()
        if pdfView.isSnipModeActive, let rect = pdfView.currentSnipRect, rect.width > 0 && rect.height > 0 {
            NSColor.systemYellow.withAlphaComponent(0.22).setFill()
            rect.fill(using: .sourceOver)

            NSColor.systemYellow.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 2.5
            let pattern: [CGFloat] = [6.0, 3.0]
            path.setLineDash(pattern, count: 2, phase: 0.0)
            path.stroke()

            drawBadge(
                text: "✂️ HD Snip \(Int(rect.width)) × \(Int(rect.height))",
                for: rect,
                in: viewport,
                tintColor: NSColor.systemYellow,
                textColor: .black
            )
        }

        // 2. Draw Sticky Note Badges (Highlights and Markups are natively drawn inside NativePDFPage with true Quartz /Multiply behind text)
        if let doc = pdfView.document,
           let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.clip(to: viewport)

            let pages = pdfView.visiblePages
            for page in pages {
                let pageIndex = doc.index(for: page)
                guard pageIndex != NSNotFound else { continue }

                for ann in page.annotations where ann.shouldDisplay {
                    guard let typeStr = ann.type else { continue }
                    let studentColor = StudentHighlightColor.closest(to: ann.color)
                    let baseColor = studentColor.solidNSColor

                    if typeStr == "Text" {
                        let viewCenter = self.convert(pdfView.convert(NSPoint(x: ann.bounds.midX, y: ann.bounds.midY), from: page), from: pdfView)
                        let badgeSize: CGFloat = 24.0
                        let badgeRect = NSRect(
                            x: viewCenter.x - badgeSize / 2.0,
                            y: viewCenter.y - badgeSize / 2.0,
                            width: badgeSize,
                            height: badgeSize
                        )

                        guard badgeRect.intersects(viewport),
                              dirtyRect.intersects(badgeRect.insetBy(dx: -8, dy: -8)) else { continue }

                        ctx.saveGState()

                        let shadow = NSShadow()
                        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
                        shadow.shadowOffset = NSSize(width: 0, height: -2)
                        shadow.shadowBlurRadius = 4
                        shadow.set()

                        baseColor.setFill()
                        let notePath = NSBezierPath(roundedRect: badgeRect, xRadius: 5.0, yRadius: 5.0)
                        notePath.fill()

                        NSColor.white.withAlphaComponent(0.6).setStroke()
                        notePath.lineWidth = 1.0
                        notePath.stroke()

                        shadow.shadowColor = nil
                        shadow.set()

                        let iconString = "📝" as NSString
                        let font = NSFont.systemFont(ofSize: 13)
                        let strRect = NSRect(x: badgeRect.minX + 3.0, y: badgeRect.minY + 2.0, width: 18, height: 18)
                        iconString.draw(in: strRect, withAttributes: [.font: font])

                        if let text = ann.contents, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let dotRect = NSRect(x: badgeRect.maxX - 6, y: badgeRect.maxY - 6, width: 5, height: 5)
                            NSColor.systemRed.setFill()
                            NSBezierPath(ovalIn: dotRect).fill()
                            NSColor.white.setStroke()
                            let dotStroke = NSBezierPath(ovalIn: dotRect)
                            dotStroke.lineWidth = 0.8
                            dotStroke.stroke()
                        }

                        ctx.restoreGState()
                    }
                }
            }
            ctx.restoreGState()
        }

        // 2. Hotspot boxes, detached figure masks, and editable/inserted figures are drawn
        //    page-locked by HotspotPageOverlayView inside each PDFPageView.

        // 2.5. Draw Crisp Retina FreeText Annotations on Visible Pages directly via CoreText vector typography
        if pdfView.document != nil {
            for page in pdfView.visiblePages {
                var pageToOverlay: CGAffineTransform?
                for ann in page.annotations where ann.shouldDisplay && ann.type == "FreeText" {
                    // Skip if currently being actively edited in InlinePDFTextView to prevent double drawing
                    if ann === inlineEditingAnnotation { continue }
                    
                    let viewRect = pdfView.convert(ann.bounds, from: page)
                    let overlayRect = self.convert(viewRect, from: pdfView)
                    guard dirtyRect.intersects(overlayRect.insetBy(dx: -4, dy: -4)) else { continue }

                    // Use the same page-space drawing as print, thumbnails and saved
                    // appearances. This retains the native face, border scale and rotation.
                    // Imported artwork may be unrelated to Contents, even when empty.
                    let clip = viewport.intersection(overlayRect)
                    guard !clip.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { continue }
                    if pageToOverlay == nil {
                        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                            self.convert(pdfView.convert(NSPoint(x: x, y: y), from: page), from: pdfView)
                        }
                        let o = point(0, 0), x = point(1, 0), y = point(0, 1)
                        pageToOverlay = CGAffineTransform(a: x.x - o.x, b: x.y - o.y,
                                                          c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y)
                    }
                    guard let pageToOverlay else { continue }
                    ctx.saveGState()
                    ctx.clip(to: clip)
                    ctx.concatenate(pageToOverlay)
                    NativeFreeTextAnnotation.withOffscreenRendering {
                        ann.draw(with: pdfView.displayBox, in: ctx)
                    }
                    ctx.restoreGState()
                }
            }
        }

        // 2.75. Software fallback sprite drawing when hardware dragSpriteLayer is hidden (e.g., while Loupe is active)
        let isInteractiveDragOrResize = isDraggingImageItem || (activeResizeHandle != nil && resizeTargetImageItemID != nil)
        let fallbackSpriteItem = pendingCommitSprite?.item ?? (isInteractiveDragOrResize ? liveImagePreviewItem : nil)
        let fallbackSpriteRect = pendingCommitSprite?.rect ?? (isInteractiveDragOrResize ? liveImageDragRect : nil)
        let fallbackSpritePage = pendingCommitSprite?.page ?? dragCandidateImagePage ?? resizeTargetImagePage ?? selectedImagePage
        if dragSpriteLayer.isHidden,
           let previewItem = fallbackSpriteItem,
           let dragRect = fallbackSpriteRect,
           let pPage = fallbackSpritePage,
           let cgImg = previewItem.cgImage,
           let ctx = NSGraphicsContext.current?.cgContext {
            let viewRect = pdfView.convert(dragRect, from: pPage)
            let overlayRect = self.convert(viewRect, from: pdfView)
            if dirtyRect.intersects(overlayRect.insetBy(dx: -8, dy: -8)) {
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(cgImg, in: overlayRect)
                ctx.restoreGState()
            }
        }

        // 2.78. Live transparent drag preview for moving a committed content-stream TextLayerItem (zero white-out!)
        if isDraggingTextLayerItem,
           let previewText = liveTextLayerPreviewItem,
           let tPage = dragCandidateTextLayerPage,
           let ctx = NSGraphicsContext.current?.cgContext {
            let scale = max(0.05, pdfView.scaleFactor)
            ctx.saveGState()
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(true)
            for run in previewText.runs where !run.text.isEmpty {
                let movedPt = CGPoint(x: run.x + liveTextLayerDragDelta.x, y: run.baselineY + liveTextLayerDragDelta.y)
                let overlayPt = self.convert(pdfView.convert(movedPt, from: tPage), from: pdfView)
                let scaledFont = PDFAnnotationEngine.makeFont(
                    baseFont: nil,
                    size: max(4.0, run.fontSize * scale),
                    isBold: run.isBold,
                    isItalic: run.isItalic
                )
                let attr = NSAttributedString(string: run.text, attributes: [
                    .font: scaledFont,
                    .foregroundColor: run.color
                ])
                let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
                ctx.textPosition = overlayPt
                CTLineDraw(ctLine, ctx)
            }
            ctx.restoreGState()
        }

        // 2.8. Draw Multi-Figure Marquee Selection Rectangle
        if let mRect = currentMarqueeRect, mRect.width > 1 && mRect.height > 1 {
            NSColor.systemPurple.withAlphaComponent(0.16).setFill()
            mRect.fill(using: .sourceOver)
            NSColor.systemPurple.setStroke()
            let mPath = NSBezierPath(rect: mRect)
            mPath.lineWidth = 1.8
            mPath.setLineDash([5.0, 3.0], count: 2, phase: 0)
            mPath.stroke()
        }

        // 3. Draw Selection Chrome: images get handles and an action bar. Text gets nothing — the
        // caret is the indicator. The frame used to be drawn here, and because the editor's frame
        // grows to the measured text width it changed shape on every keystroke, which is the
        // opposite of editing a document.
        if inlineTextView != nil, inlineEditingTextLayerID != nil {
            // Actively editing: draw no frame at all. The one exception is a paragraph that has
            // outgrown its space, where a faint tint over the band it has taken from the
            // paragraph below says so without putting a box round anything.
            if let band = activeBlockOverflowBand(), band.height > 1.0 {
                NSColor.systemOrange.withAlphaComponent(0.10).setFill()
                NSBezierPath(rect: band).fill()
                NSColor.systemOrange.withAlphaComponent(0.45).setStroke()
                let rule = NSBezierPath()
                rule.move(to: NSPoint(x: band.minX, y: band.minY))
                rule.line(to: NSPoint(x: band.maxX, y: band.minY))
                rule.lineWidth = 1.0
                rule.setLineDash([3.0, 3.0], count: 2, phase: 0)
                rule.stroke()
            }
        } else if let selText = activeSelectedTextLayerDisplay() {
            drawSelectionFrame(forPdfRect: selText.rect, on: selText.page, includeHandles: false, isTextStyle: true)
        }
        if let selAnn = selectedTextAnnotation, let selPage = selectedTextAnnotationPage {
            drawSelectionFrame(forPdfRect: selAnn.bounds, on: selPage, includeHandles: inlineTextView == nil, isTextStyle: true)
        }
        if let selImg = activeSelectedImageDisplay(),
           (dragChromeLayer.isHidden || activeChromeItemID != selImg.item.id) {
            drawSelectionFrame(forPdfRect: selImg.rect, on: selImg.page, includeHandles: true, isTextStyle: false, strokeColor: NSColor.systemTeal.withAlphaComponent(0.95))
        }
        drawSelectionActionBarIfNeeded()

        // 3.5. Smart Center Alignment Guides when dragging Editable Figures (software fallback when hardware chrome is hidden)
        if dragChromeLayer.isHidden,
           (activeSnapVerticalOverlayX != nil || activeSnapHorizontalOverlayY != nil) {
            NSColor.systemCyan.withAlphaComponent(0.85).setStroke()
            let guidePath = NSBezierPath()
            guidePath.lineWidth = 1.0
            guidePath.setLineDash([4.0, 3.0], count: 2, phase: 0)
            if let gx = activeSnapVerticalOverlayX {
                guidePath.move(to: NSPoint(x: gx, y: viewport.minY))
                guidePath.line(to: NSPoint(x: gx, y: viewport.maxY))
            }
            if let gy = activeSnapHorizontalOverlayY {
                guidePath.move(to: NSPoint(x: viewport.minX, y: gy))
                guidePath.line(to: NSPoint(x: viewport.maxX, y: gy))
            }
            guidePath.stroke()
        }

        // 4. Draw Magnifying Loupe (software fallback only when GPU CALayer loupe is disabled)
        if !HardwareProfile.current.gpuLoupeEnabled {
            drawLoupe(in: dirtyRect)
        }
    }

    // MARK: - Magnifying Loupe Drawing
    func drawLoupe(in dirtyRect: NSRect) {
        guard (isOptionKeyPressed || isLoupeEnabled),
              let pdfView = pdfView,
              let mousePoint = currentMousePoint,
              bounds.contains(mousePoint) else { return }

        let mouseInPdf = pdfView.convert(mousePoint, from: self)
        guard let page = pdfView.page(for: mouseInPdf, nearest: true) else { return }

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let pagePoint = pdfView.convert(mouseInPdf, to: page)

        let loupeRadius: CGFloat = 85.0
        let loupeDiameter: CGFloat = loupeRadius * 2.0
        let loupeRect = NSRect(
            x: mousePoint.x - loupeRadius,
            y: mousePoint.y - loupeRadius,
            width: loupeDiameter,
            height: loupeDiameter
        )

        ctx.saveGState()

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.40)
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowBlurRadius = 12
        shadow.set()

        NSColor.white.setFill()
        let circlePath = NSBezierPath(ovalIn: loupeRect)
        circlePath.fill()
        
        // Clear shadow immediately so it does NOT apply to page.draw or bezel strokes!
        NSShadow().set()

        // Vector Magnification (scales relative to current view zoom, min 2.0x boost)
        ctx.saveGState()
        circlePath.addClip()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high

        let transform = page.transform(for: pdfView.displayBox)
        let visualPoint = pagePoint.applying(transform)
        let zoomFactor = max(2.0, pdfView.scaleFactor * 1.5)
        let displayRect = page.bounds(for: pdfView.displayBox).applying(transform).standardized

        let pageIdx = pdfView.document?.index(for: page) ?? -1
        let annCount = page.annotations.count
        let imgRev = NativePDFPage.liveRevision(for: page)
        let desiredScale = min(5.0, max(3.0, zoomFactor * (window?.backingScaleFactor ?? 2.0)))

        if loupeCachedImage == nil ||
           loupeCachedPageIndex != pageIdx ||
           loupeCachedAnnotationCount != annCount ||
           loupeCachedImageRevision != imgRev ||
           abs(loupeCachedScale - desiredScale) > 0.75 {
            loupeCachedImage = NativePDFExtractor.shared.renderRetinaCGImage(page: page, scale: desiredScale)
            loupeCachedPageIndex = pageIdx
            loupeCachedAnnotationCount = annCount
            loupeCachedImageRevision = imgRev
            loupeCachedScale = desiredScale
            loupeCachedDisplayRect = displayRect
        }

        ctx.translateBy(x: loupeRect.midX, y: loupeRect.midY)
        ctx.scaleBy(x: zoomFactor, y: zoomFactor)
        ctx.translateBy(x: -visualPoint.x, y: -visualPoint.y)

        if let cachedCG = loupeCachedImage {
            ctx.draw(cachedCG, in: loupeCachedDisplayRect)
        } else {
            NativeFreeTextAnnotation.withOffscreenRendering {
                page.draw(with: pdfView.displayBox, to: ctx)
            }
        }
        ctx.restoreGState()

        // Bezel
        NSColor(white: 0.12, alpha: 0.95).setStroke()
        circlePath.lineWidth = 3.5
        circlePath.stroke()

        let innerRim = NSBezierPath(ovalIn: loupeRect.insetBy(dx: 2.5, dy: 2.5))
        NSColor.white.withAlphaComponent(0.4).setStroke()
        innerRim.lineWidth = 1.0
        innerRim.stroke()

        // Reticle
        let reticleColor = NSColor.systemTeal.withAlphaComponent(0.7)
        reticleColor.setStroke()
        let cx = loupeRect.midX
        let cy = loupeRect.midY
        let reticlePath = NSBezierPath()
        reticlePath.move(to: NSPoint(x: cx - 12, y: cy))
        reticlePath.line(to: NSPoint(x: cx + 12, y: cy))
        reticlePath.move(to: NSPoint(x: cx, y: cy - 12))
        reticlePath.line(to: NSPoint(x: cx, y: cy + 12))
        reticlePath.lineWidth = 1.2
        reticlePath.stroke()

        drawBadge(
            text: "🔬 2.5× Loupe",
            for: NSRect(x: cx - 44, y: loupeRect.minY - 14, width: 88, height: 18),
            tintColor: NSColor.black.withAlphaComponent(0.85),
            textColor: .white
        )

        ctx.restoreGState()
    }

    func drawBadge(text: String, for rect: NSRect, in viewport: NSRect? = nil, tintColor: NSColor, textColor: NSColor = .white) {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 3
        let badgeW = textSize.width + padX * 2
        let badgeH = textSize.height + padY * 2

        let vp = viewport ?? bounds
        let badgeX = max(vp.minX + 6, min(rect.minX, vp.maxX - badgeW - 6))

        let badgeY: CGFloat
        if rect.maxY + badgeH + 4 <= vp.maxY {
            badgeY = rect.maxY + 4
        } else {
            // Flip inside the rect near top so it never draws over top boundary/toolbar
            badgeY = max(vp.minY + 6, rect.maxY - badgeH - 4)
        }
        let badgeRect = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
        guard vp.intersects(badgeRect) else { return }

        let path = NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5)
        tintColor.withAlphaComponent(0.95).setFill()
        path.fill()

        (text as NSString).draw(
            at: NSPoint(x: badgeX + padX, y: badgeY + padY),
            withAttributes: attrs
        )
    }
}

// MARK: - PDFOverlayView NSTextViewDelegate
extension PDFOverlayView: NSTextViewDelegate {

    /// Newly typed characters must use the typeface's own advances.
    ///
    /// The per-character kern that makes an *original* run match the page's width belongs to those
    /// characters only. Left in `typingAttributes` it would be inherited by whatever is typed next,
    /// so a new character would carry the previous one's width compensation and the line would
    /// creep. Only the run's real character spacing is carried forward.
    public func textViewDidChangeSelection(_ notification: Notification) {
        guard let tv = inlineTextView, let storage = tv.textStorage else { return }
        let scale = max(0.05, inlineEditingTextLayerAppliedScale)
        let caret = tv.selectedRange().location

        var typing = tv.typingAttributes
        let referenceIndex = min(max(0, caret - 1), max(0, storage.length - 1))
        let state = storage.length > 0
            ? (storage.pdfTextState(at: referenceIndex) ?? PDFRunTextState.default)
            : PDFRunTextState.default
        if let carried = Self.typingKern(forCharSpace: state.charSpace, scale: scale) {
            typing[.kern] = carried
        } else {
            typing.removeValue(forKey: .kern)
        }
        tv.typingAttributes = typing
    }

    /// The kern newly typed characters should carry: the run's real character spacing, and nothing
    /// else. `nil` means no kern at all.
    ///
    /// The per-character width compensation applied to *original* characters must never be
    /// inherited here. It exists to make those specific glyphs match the page's `/Widths`; applied
    /// to a new character it would add a width correction that belongs to a different glyph, and
    /// the line would creep as you type.
    static func typingKern(forCharSpace charSpace: CGFloat, scale: CGFloat) -> CGFloat? {
        let scaled = charSpace * max(0.05, scale)
        return abs(scaled) > 1e-6 ? scaled : nil
    }

    public func textDidChange(_ notification: Notification) {
        guard let tv = inlineTextView,
              let page = inlineEditingPage,
              let pdfView = pdfView else { return }

        // The first keystroke is what makes this session a real edit rather than a visit.
        didModifyTextDuringSession = true

        if inlineEditingTextLayerID != nil {
            resizeTextLayerInlineEditorFrame(tv, on: page)
            self.repaintWithHotspots()
            return
        }

        guard let ann = inlineEditingAnnotation else { return }
        
        let newText = tv.string
        ann.contents = newText
        ann.modificationDate = Date()
        
        let baseFont = ann.font ?? NSFont.systemFont(ofSize: 14)
        let scale = pdfView.scaleFactor
        let scaledFont = PDFAnnotationEngine.makeFont(
            baseFont: nil,
            size: baseFont.pointSize * scale,
            isBold: baseFont.fontDescriptor.symbolicTraits.contains(.bold),
            isItalic: baseFont.fontDescriptor.symbolicTraits.contains(.italic)
        )
        // Rescale each run's own face rather than imposing one font over the whole storage, which
        // would flatten a box holding mixed bold or differently sized runs on every zoom.
        let zoomRatio = scale / max(0.0001, tv.appliedZoomScale)
        tv.applyZoomScale(scale)
        if tv.textStorage?.length ?? 0 > 0 {
            tv.rescaleRunFonts(by: zoomRatio)
        } else {
            tv.font = scaledFont
        }

        let pageBounds = page.bounds(for: .mediaBox)
        let minW: CGFloat = newText.isEmpty ? 96.0 : 16.0
        let maxW = max(minW, pageBounds.width - 20.0)
        let fixedW = (ann as? NativeFreeTextAnnotation)?.explicitWidth
        let measureStr = newText.isEmpty ? "Type text…" : newText
        let newSize = PDFAnnotationEngine.calculateFreeTextSize(for: measureStr, font: baseFont, minWidth: minW, maxWidth: maxW, fixedWidth: fixedW)
        
        let topY = ann.bounds.maxY
        let newOriginY = max(pageBounds.minY + 2, topY - newSize.height)
        ann.bounds = CGRect(x: ann.bounds.origin.x, y: newOriginY, width: newSize.width, height: newSize.height)
        
        let viewRect = pdfView.convert(ann.bounds, from: page)
        let overlayRect = self.convert(viewRect, from: pdfView)
        tv.frame = overlayRect
        self.repaintWithHotspots()
    }
}


