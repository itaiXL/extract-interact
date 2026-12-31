//
//  PDFDocumentSaver.swift
//  ExtractInteract
//
//  Safe saving for PDF documents: the new file is written next to nothing the user can see,
//  checked, and only then swapped into place, so an interrupted save never damages the original.
//

import AppKit
import CryptoKit
import Foundation
import PDFKit
import os

private nonisolated let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "PDFDocumentSaver")

nonisolated enum PDFDocumentSaver {

    enum SaveError: LocalizedError {
        case couldNotWrite(String)
        case writtenFileIsUnreadable(String)
        case couldNotReplace(String, underlying: Error)
        case writtenFileDiffers(String)
        case notAPDF(String)
        case changedOnDisk(String)

        var errorDescription: String? {
            switch self {
            case .couldNotWrite(let name):
                return "The PDF could not be written for “\(name)”."
            case .writtenFileIsUnreadable(let name):
                return "The saved copy of “\(name)” could not be read back, so the original was left unchanged."
            case .couldNotReplace(let name, let underlying):
                return "“\(name)” could not be replaced: \(underlying.localizedDescription)"
            case .writtenFileDiffers(let name):
                return "The saved copy of “\(name)” did not match the original, so the original was left unchanged."
            case .notAPDF(let name):
                return "“\(name)” is not a PDF, so nothing was written to it."
            case .changedOnDisk(let name):
                return "“\(name)” was changed by another app since it was opened here, so it was left as it is."
            }
        }
    }

    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath() { return true }
        guard let lhs = DiskStamp(of: a), let rhs = DiskStamp(of: b),
              let number = lhs.fileNumber, let device = lhs.deviceNumber else { return false }
        return number == rhs.fileNumber && device == rhs.deviceNumber
    }

    // MARK: - Backups the app keeps itself

    /// How many backups of one file are kept, newest first.
    static let keptBackupCount = 3
    /// Backups older than this are removed the next time that file is backed up.
    static let backupLifetime: TimeInterval = 30 * 24 * 3600

    /// A copy of a file taken just before the app wrote to it.
    struct AppBackup: Sendable, Equatable {
        let url: URL
        let date: Date
    }

    /// Where backups of `url` live. Keyed by a hash of the path so a long or unusual name never
    /// matters, inside the app's own container, so the sandbox needs no extra permission.
    static func backupFolder(for url: URL) -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        let key = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return support
            .appendingPathComponent("ExtractInteract", isDirectory: true)
            .appendingPathComponent("Backups", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    /// Name of the pinned pre-session backup kept separate from rolling `appBackups(of:)`.
    private static let sessionOriginalFilename = "session-original.pdf"
    private static let sessionPinLock = NSLock()
    private nonisolated(unsafe) static var sessionPinnedURLKeys: Set<String> = []

    /// Coordinates a consistent read snapshot copy of `source` to `destination` so APFS clones never race iCloud Drive.
    @discardableResult
    private static func coordinatedCopy(from source: URL, to destination: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path) else { return false }
        var coordError: NSError?
        var copySuccess = false
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: source, options: .withoutChanges, error: &coordError
        ) { coordinatedURL in
            do {
                try fileManager.copyItem(at: coordinatedURL, to: destination)
                copySuccess = true
            } catch {
                log.notice("Coordinated copy failed")
            }
        }
        return copySuccess && coordError == nil
    }

    /// Pins one pre-session APFS clone of `url` during this app session so even after rolling backups rotate,
    /// the original pre-session file remains recoverable via `sessionOriginalBackup(of:)`.
    @discardableResult
    static func ensureSessionOriginalBackup(of url: URL) -> AppBackup? {
        let key = url.standardizedFileURL.path
        sessionPinLock.lock()
        let alreadyPinned = sessionPinnedURLKeys.contains(key)
        sessionPinLock.unlock()

        let fileManager = FileManager.default
        guard let folder = backupFolder(for: url) else { return nil }
        let destination = folder.appendingPathComponent(sessionOriginalFilename)

        if alreadyPinned, fileManager.fileExists(atPath: destination.path) {
            let date = (try? destination.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            return AppBackup(url: destination, date: date)
        }

        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let staged = folder.appendingPathComponent(".pin-" + UUID().uuidString)
            defer { try? fileManager.removeItem(at: staged) }
            guard coordinatedCopy(from: url, to: staged) else { return nil }
            sessionPinLock.lock()
            defer { sessionPinLock.unlock() }
            if sessionPinnedURLKeys.contains(key), let existing = sessionOriginalBackup(of: url) {
                return existing
            }
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fileManager.moveItem(at: staged, to: destination)
            }
            let now = Date()
            try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: destination.path)
            try? Data(url.standardizedFileURL.path.utf8)
                .write(to: folder.appendingPathComponent("source.txt"), options: .atomic)
            sessionPinnedURLKeys.insert(key)
            return AppBackup(url: destination, date: now)
        } catch {
            log.notice("Could not pin pre-session backup")
            return nil
        }
    }

    /// Returns the pinned pre-session backup of `url`, if one has been created.
    static func sessionOriginalBackup(of url: URL) -> AppBackup? {
        guard let folder = backupFolder(for: url) else { return nil }
        let destination = folder.appendingPathComponent(sessionOriginalFilename)
        guard FileManager.default.fileExists(atPath: destination.path) else { return nil }
        let date = (try? destination.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        return AppBackup(url: destination, date: date)
    }

    /// Copies the file as it is now into the app's backups, before it is written to.
    ///
    /// This does not rely on the system's version store, which silently keeps nothing for files
    /// in iCloud Drive — exactly where course files tend to live. On APFS the copy is a clone, so
    /// it costs no space until the original changes.
    @discardableResult
    static func keepBackup(of url: URL, now: Date = Date()) -> AppBackup? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path), let folder = backupFolder(for: url) else { return nil }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let unique = UUID().uuidString.prefix(8)
            let destination = folder.appendingPathComponent("\(formatter.string(from: now))-\(unique).pdf")
            guard coordinatedCopy(from: url, to: destination) else { return nil }
            try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: destination.path)
            // A note of what this was a backup of, for anyone looking in the folder by hand.
            try? Data(url.standardizedFileURL.path.utf8)
                .write(to: folder.appendingPathComponent("source.txt"), options: .atomic)
            pruneBackups(of: url, now: now)
            return AppBackup(url: destination, date: now)
        } catch {
            log.notice("No backup kept")
            return nil
        }
    }

    /// The app's backups of `url`, newest first (excludes the separately managed `session-original.pdf`).
    static func appBackups(of url: URL) -> [AppBackup] {
        guard let folder = backupFolder(for: url),
              let entries = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return [] }
        return entries
            .filter {
                $0.pathExtension.lowercased() == "pdf"
                    && $0.lastPathComponent != sessionOriginalFilename
            }
            .compactMap { entry in
                let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return date.map { AppBackup(url: entry, date: $0) }
            }
            .sorted { $0.date > $1.date }
    }

    private static func pruneBackups(of url: URL, now: Date) {
        let backups = appBackups(of: url)
        for (index, backup) in backups.enumerated()
        where index >= keptBackupCount || now.timeIntervalSince(backup.date) > backupLifetime {
            try? FileManager.default.removeItem(at: backup.url)
        }
    }

    /// Puts a backup back in place of the file, keeping what is there now as a backup first.
    static func restore(_ backup: AppBackup, to url: URL) throws {
        guard PDFDocument(url: backup.url)?.pageCount ?? 0 > 0 else {
            throw SaveError.writtenFileIsUnreadable(backup.url.lastPathComponent)
        }
        keepBackup(of: url)
        try replace(url, withContentsOf: backup.url)
    }

    // MARK: - Earlier saves inside the file

    /// The file as it stood before one of its incremental saves.
    ///
    /// The app saves edits by appending to the file, so every earlier state is still in it, byte
    /// for byte, up to that save's `%%EOF`. Cutting the file there gives that state back exactly.
    struct SavedRevision: Sendable, Equatable {
        /// How many saves back: 1 is the state before the most recent one.
        let savesBack: Int
        /// The length of the file at that point.
        let byteCount: Int
    }

    /// Earlier states recorded in the file itself, most recent first.
    static func earlierRevisions(of url: URL) -> [SavedRevision] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        return earlierRevisions(in: data)
    }

    static func earlierRevisions(in data: Data) -> [SavedRevision] {
        let marker = Array("%%EOF".utf8)
        var ends: [Int] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= marker.count else { return }
            var index = 0
            while index <= bytes.count - marker.count {
                if bytes[index] == 0x25,
                   bytes[index + 1] == 0x25,
                   bytes[index + 2] == 0x45,
                   bytes[index + 3] == 0x4F,
                   bytes[index + 4] == 0x46 {
                    var end = index + marker.count
                    // Keep the end-of-line that belongs to the marker.
                    if end < bytes.count, bytes[end] == 0x0D { end += 1 }
                    if end < bytes.count, bytes[end] == 0x0A { end += 1 }
                    // Verify this `%%EOF` follows an actual `startxref <offset>` trailer rather than
                    // arbitrary literal `%%EOF` bytes inside a compressed content/object stream.
                    let lookbackStart = max(0, index - 96)
                    let tailSlice = String(bytes: bytes[lookbackStart..<index], encoding: .isoLatin1) ?? ""
                    let tokens = tailSlice.split(whereSeparator: { $0.isWhitespace })
                    if tokens.count >= 2,
                       tokens[tokens.count - 2] == "startxref",
                       let xrefOffset = Int(tokens[tokens.count - 1]),
                       xrefOffset >= 0 {
                        ends.append(end)
                    }
                    index = end
                } else {
                    index += 1
                }
            }
        }
        // The last marker is the file as it is now.
        guard ends.count > 1 else { return [] }
        // A linearized file carries a marker after its first-page section, which is not a
        // complete document on its own; the open check at restore time catches any other case.
        let head = data.prefix(1024)
        let isLinearized = String(decoding: head, as: UTF8.self).contains("/Linearized")
        var earlier = Array(ends.dropLast())
        if isLinearized, !earlier.isEmpty { earlier.removeFirst() }
        return earlier.reversed().enumerated().map { offset, end in
            SavedRevision(savesBack: offset + 1, byteCount: end)
        }
    }

    /// Puts the file back as it was before one of its saves. What is there now is kept as a backup
    /// first, so this can itself be reverted.
    static func restore(_ revision: SavedRevision, of url: URL) throws {
        let fileManager = FileManager.default
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard revision.byteCount > 64, revision.byteCount < data.count else {
            throw SaveError.couldNotWrite(url.lastPathComponent)
        }
        let folder = fileManager.temporaryDirectory.appendingPathComponent("ExtractInteractRestore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }
        let candidate = folder.appendingPathComponent(url.lastPathComponent)
        try data.prefix(revision.byteCount).write(to: candidate)
        guard let check = PDFDocument(url: candidate), check.pageCount > 0 else {
            throw SaveError.writtenFileIsUnreadable(url.lastPathComponent)
        }
        keepBackup(of: url)
        try replace(url, withContentsOf: candidate)
    }

    /// Replaces `url` with a copy of `source`, coordinated so iCloud and other apps see one change.
    private static func replace(_ url: URL, withContentsOf source: URL) throws {
        let fileManager = FileManager.default
        let staging = fileManager.temporaryDirectory.appendingPathComponent("ExtractInteractSwap-\(UUID().uuidString).pdf")
        try fileManager.copyItem(at: source, to: staging)
        defer { try? fileManager.removeItem(at: staging) }
        var coordinationError: NSError?
        var replaceError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            do {
                _ = try fileManager.replaceItemAt(coordinatedURL, withItemAt: staging)
            } catch {
                replaceError = error
            }
        }
        if let error = replaceError ?? coordinationError {
            throw SaveError.couldNotReplace(url.lastPathComponent, underlying: error)
        }
    }

    // MARK: - Earlier versions

    /// How many earlier versions of one file are kept.
    static let keptVersionCount = 20

    /// Keeps the file's current contents as an earlier version in the system's version store (the one
    /// behind "Revert To" in other apps), so a later save can be undone. Returns false if the volume
    /// does not support versions or the file could not be read.
    @discardableResult
    static func preserveCurrentVersion(of url: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return false }
        let copy = fileManager.temporaryDirectory.appendingPathComponent("ExtractInteractVersion-\(UUID().uuidString).pdf")
        do {
            guard coordinatedCopy(from: url, to: copy) else { return false }
            _ = try NSFileVersion.addOfItem(at: url, withContentsOf: copy, options: .byMoving)
        } catch {
            try? fileManager.removeItem(at: copy)
            log.notice("No earlier version kept")
            return false
        }
        // Keep the store bounded: drop the oldest versions beyond the limit.
        let versions = earlierVersions(of: url)
        for version in versions.dropFirst(keptVersionCount) {
            try? version.remove()
        }
        return true
    }

    /// Earlier versions of the file, newest first.
    static func earlierVersions(of url: URL) -> [NSFileVersion] {
        (NSFileVersion.otherVersionsOfItem(at: url) ?? [])
            .sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
    }

    /// Puts an earlier version back in place of the file. What is there now is kept as a version first,
    /// so reverting can itself be undone.
    static func restore(_ version: NSFileVersion, to url: URL) throws {
        keepBackup(of: url)
        preserveCurrentVersion(of: url)

        let fileManager = FileManager.default
        let stagingFallback = fileManager.temporaryDirectory
            .appendingPathComponent("ExtractInteractVersionFallback-\(UUID().uuidString).pdf")
        let hasFallback = coordinatedCopy(from: version.url, to: stagingFallback)
        defer { try? fileManager.removeItem(at: stagingFallback) }

        var coordinationError: NSError?
        var replaceError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            do {
                _ = try version.replaceItem(at: coordinatedURL, options: [])
            } catch {
                replaceError = error
            }
        }
        if let error = replaceError ?? coordinationError {
            throw SaveError.couldNotReplace(url.lastPathComponent, underlying: error)
        }
        if (PDFDocument(url: url)?.pageCount ?? 0) == 0,
           hasFallback,
           (PDFDocument(url: stagingFallback)?.pageCount ?? 0) > 0 {
            try replace(url, withContentsOf: stagingFallback)
        }
    }

    // MARK: - Saving

    /// What identifies the contents of a file on disk well enough to notice another app changing it:
    /// size and modification date. Extended attributes (Finder tags, the viewer's bookmarks) do not
    /// touch either, so this app's own bookkeeping never looks like a change.
    struct DiskStamp: Equatable, Sendable {
        let size: Int64
        let modified: Date
        // An atomic replacement can retain length and timestamp. File identity also
        // changes in that case, while viewer-state extended attributes leave it intact.
        let fileNumber: UInt64?
        let deviceNumber: UInt64?

        init?(of url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int64,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            self.size = size
            self.modified = modified
            self.fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            self.deviceNumber = (attributes[.systemNumber] as? NSNumber)?.uint64Value
        }
    }

    // MARK: - Off-main-thread mutation snapshots

    nonisolated struct RGBAColor: Sendable, Hashable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        init?(nsColor: NSColor?) {
            guard let c = nsColor else { return nil }
            let srgb = c.usingColorSpace(.sRGB) ?? c
            self.r = srgb.redComponent
            self.g = srgb.greenComponent
            self.b = srgb.blueComponent
            self.a = srgb.alphaComponent
        }

        var nsColor: NSColor {
            if a <= 0.0001 { return .clear }
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    nonisolated enum InkPathElement: Sendable, Hashable {
        case move(CGPoint)
        case line(CGPoint)
        case cubic(CGPoint, CGPoint, CGPoint)
        case quadratic(CGPoint, CGPoint)
        case close
    }

    nonisolated struct AnnotationSnapshot: Sendable, Hashable {
        let subtype: String
        let uniqueName: String?
        let bounds: CGRect
        let color: RGBAColor
        let interiorColor: RGBAColor?
        let shouldDisplay: Bool
        let shouldPrint: Bool
        let contents: String?
        let userName: String?
        let modificationDate: Date?
        let quadrilateralPoints: [CGPoint]?
        let borderLineWidth: CGFloat?
        let borderStyleRaw: Int?
        let dashPattern: [Double]?
        let icon: PDFTextAnnotationIconType?
        let hasPopup: Bool
        // FreeText
        let fontName: String?
        let fontFamily: String?
        let fontSize: CGFloat?
        let isBold: Bool
        let isItalic: Bool
        let fontColor: RGBAColor?
        let alignmentRaw: Int
        let hasBackgroundFill: Bool
        let customBackgroundColor: RGBAColor?
        let explicitWidth: CGFloat?
        let isNativeFreeText: Bool
        // Ink
        let inkPaths: [[InkPathElement]]?
        // Line
        let startPoint: CGPoint?
        let endPoint: CGPoint?
        let startLineStyleRaw: Int?
        let endLineStyleRaw: Int?

        static func isNonInteractivePreserved(_ ann: PDFAnnotation) -> Bool {
            let t = (ann.type ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return t == "Link" || t == "Widget" || t == "Popup" || ann.destination != nil || ann.url != nil
        }

        private static let supportedSubtypes: Set<String> = [
            "Highlight", "Underline", "StrikeOut", "Text", "FreeText", "Ink", "Square", "Circle", "Line"
        ]

        // Call only from the owning document's isolation domain. The save worker
        // reads its own private annotations and never uses the shared font manager.
        static func capture(from ann: PDFAnnotation) -> AnnotationSnapshot? {
            let normalizedType = (ann.type ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard supportedSubtypes.contains(normalizedType) else { return nil }

            let quads: [CGPoint]? = ann.quadrilateralPoints?.map(\.pointValue)
            let borderW = ann.border?.lineWidth
            let borderStyle = ann.border?.style.rawValue

            var fontName: String? = nil
            var fontFamily: String? = nil
            var fontSize: CGFloat? = nil
            var isBold = false
            var isItalic = false
            if let f = ann.font {
                fontName = f.fontName
                fontFamily = f.familyName
                fontSize = f.pointSize
                let traits = f.fontDescriptor.symbolicTraits
                isBold = traits.contains(.bold)
                isItalic = traits.contains(.italic)
            }

            let native = ann as? NativeFreeTextAnnotation
            let isTextBox = normalizedType == "FreeText"
            let color = isTextBox ? NativeFreeTextAnnotation.backgroundFill(of: ann) : ann.color
            let hasBg = isTextBox && color.alphaComponent > 0.05
            let customBg = isTextBox ? RGBAColor(nsColor: color) : nil

            var capturedInk: [[InkPathElement]]? = nil
            if normalizedType == "Ink", let paths = ann.paths {
                var list: [[InkPathElement]] = []
                for bp in paths {
                    var pts: [InkPathElement] = []
                    for i in 0..<bp.elementCount {
                        var ptArray = [NSPoint](repeating: .zero, count: 3)
                        let elem = bp.element(at: i, associatedPoints: &ptArray)
                        switch elem {
                        case .moveTo: pts.append(.move(ptArray[0]))
                        case .lineTo: pts.append(.line(ptArray[0]))
                        case .cubicCurveTo: pts.append(.cubic(ptArray[2], ptArray[0], ptArray[1]))
                        case .quadraticCurveTo: pts.append(.quadratic(ptArray[1], ptArray[0]))
                        case .closePath: pts.append(.close)
                        @unknown default: return nil
                        }
                    }
                    if !pts.isEmpty { list.append(pts) }
                }
                capturedInk = list
            }

            return AnnotationSnapshot(
                subtype: normalizedType,
                uniqueName: ann.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String,
                bounds: ann.bounds,
                color: RGBAColor(nsColor: color) ?? RGBAColor(r: 0, g: 0, b: 0, a: 0),
                interiorColor: RGBAColor(nsColor: ann.interiorColor),
                shouldDisplay: ann.shouldDisplay,
                shouldPrint: ann.shouldPrint,
                contents: ann.contents,
                userName: ann.userName,
                modificationDate: ann.modificationDate,
                quadrilateralPoints: quads,
                borderLineWidth: borderW,
                borderStyleRaw: borderStyle,
                dashPattern: (ann.border?.dashPattern as? [NSNumber])?.map(\.doubleValue),
                icon: normalizedType == "Text" ? ann.iconType : nil,
                hasPopup: ann.popup != nil,
                fontName: fontName,
                fontFamily: fontFamily,
                fontSize: fontSize,
                isBold: isBold,
                isItalic: isItalic,
                fontColor: RGBAColor(nsColor: ann.fontColor),
                alignmentRaw: ann.alignment.rawValue,
                hasBackgroundFill: hasBg,
                customBackgroundColor: customBg,
                explicitWidth: native?.explicitWidth,
                isNativeFreeText: native != nil,
                inkPaths: capturedInk,
                startPoint: normalizedType == "Line" ? ann.startPoint : nil,
                endPoint: normalizedType == "Line" ? ann.endPoint : nil,
                startLineStyleRaw: normalizedType == "Line" ? ann.startLineStyle.rawValue : nil,
                endLineStyleRaw: normalizedType == "Line" ? ann.endLineStyle.rawValue : nil
            )
        }

        func makePDFAnnotation() -> PDFAnnotation {
            let pdfSubtype: PDFAnnotationSubtype
            switch subtype {
            case "Highlight": pdfSubtype = .highlight
            case "Underline": pdfSubtype = .underline
            case "StrikeOut": pdfSubtype = .strikeOut
            case "Text": pdfSubtype = .text
            case "FreeText": pdfSubtype = .freeText
            case "Ink": pdfSubtype = .ink
            case "Square": pdfSubtype = .square
            case "Circle": pdfSubtype = .circle
            case "Line": pdfSubtype = .line
            default: pdfSubtype = .highlight
            }

            let ann: PDFAnnotation
            if subtype == "FreeText" {
                let native = NativeFreeTextAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
                native.hasBackgroundFill = hasBackgroundFill
                native.customBackgroundColor = customBackgroundColor?.nsColor ?? .clear
                native.explicitWidth = explicitWidth
                native.font = resolvedFont()
                native.fontColor = fontColor?.nsColor ?? .black
                native.alignment = NSTextAlignment(rawValue: alignmentRaw) ?? .left
                ann = native
            } else {
                ann = PDFAnnotation(bounds: bounds, forType: pdfSubtype, withProperties: nil)
            }

            ann.color = color.nsColor
            if let interiorColor { ann.interiorColor = interiorColor.nsColor }
            ann.shouldDisplay = shouldDisplay
            ann.shouldPrint = shouldPrint
            ann.contents = contents
            ann.userName = userName
            ann.modificationDate = modificationDate
            if let icon { ann.iconType = icon }
            if let uniqueName {
                ann.setValue(uniqueName, forAnnotationKey: PDFAnnotationKey(rawValue: "/NM"))
            }

            if let quads = quadrilateralPoints, !quads.isEmpty {
                ann.quadrilateralPoints = quads.map { NSValue(point: $0) }
            }
            if let lw = borderLineWidth {
                let border = PDFBorder()
                border.lineWidth = lw
                if let styleRaw = borderStyleRaw, let st = PDFBorderStyle(rawValue: styleRaw) {
                    border.style = st
                }
                if let dashPattern { border.dashPattern = dashPattern.map { NSNumber(value: $0) } }
                ann.border = border
            }
            if subtype == "Ink", let inkPaths {
                for pts in inkPaths where !pts.isEmpty {
                    let bp = NSBezierPath()
                    for element in pts {
                        switch element {
                        case .move(let p): bp.move(to: p)
                        case .line(let p): bp.line(to: p)
                        case .cubic(let end, let c1, let c2): bp.curve(to: end, controlPoint1: c1, controlPoint2: c2)
                        case .quadratic(let end, let control): bp.curve(to: end, controlPoint: control)
                        case .close: bp.close()
                        }
                    }
                    ann.add(bp)
                }
            }
            if subtype == "Line" {
                if let sp = startPoint { ann.startPoint = sp }
                if let ep = endPoint { ann.endPoint = ep }
                if let sr = startLineStyleRaw, let s = PDFLineStyle(rawValue: sr) { ann.startLineStyle = s }
                if let er = endLineStyleRaw, let e = PDFLineStyle(rawValue: er) { ann.endLineStyle = e }
            }
            return ann
        }

        private func resolvedFont() -> NSFont {
            let size = fontSize ?? 14.0
            if let fontName, let exact = NSFont(name: fontName, size: size) {
                return exact
            }
            if let family = fontFamily, !family.isEmpty, !family.hasPrefix(".") {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if isBold { traits.insert(.bold) }
                if isItalic { traits.insert(.italic) }
                let descriptor = NSFontDescriptor(fontAttributes: [.family: family]).withSymbolicTraits(traits)
                if let matched = NSFont(descriptor: descriptor, size: size) { return matched }
            }
            let fallbackName: String
            if isBold && isItalic { fallbackName = "Helvetica-BoldOblique" }
            else if isBold { fallbackName = "Helvetica-Bold" }
            else if isItalic { fallbackName = "Helvetica-Oblique" }
            else { fallbackName = "Helvetica" }
            return NSFont(name: fallbackName, size: size) ?? NSFont.systemFont(ofSize: size)
        }
    }


    /// The user can delete either of two marks with identical editable properties.
    /// Keep identity in memory only. Never inject IDs into an imported PDF.
    @MainActor
    final class AnnotationOrder {
        private static var key: UInt8 = 0
        private let source = NSMapTable<PDFAnnotation, NSNumber>(keyOptions: [.weakMemory, .objectPointerPersonality],
                                                               valueOptions: .strongMemory)
        private var explicitBorders = Set<Int>()

        private init(_ page: PDFPage) {
            var array: CGPDFArrayRef?
            if let dict = page.pageRef?.dictionary {
                CGPDFDictionaryGetArray(dict, "Annots", &array)
            }
            guard let array else { return }
            let count = CGPDFArrayGetCount(array)
            let annotations = page.annotations
            // PDFKit can omit unsupported objects. Never align a shortened list
            // by guessing. A new annotation appended at the end has no source slot.
            guard annotations.count >= count else { return }
            for (index, ann) in annotations.prefix(count).enumerated() {
                var item: CGPDFDictionaryRef?
                var name: UnsafePointer<CChar>?
                guard CGPDFArrayGetDictionary(array, index, &item), let item,
                      CGPDFDictionaryGetName(item, "Subtype", &name), let name,
                      String(cString: name) == ann.type else { continue }
                source.setObject(NSNumber(value: index), forKey: ann)
                var border: CGPDFObjectRef?
                if CGPDFDictionaryGetObject(item, "Border", &border) || CGPDFDictionaryGetObject(item, "BS", &border) {
                    explicitBorders.insert(index)
                }
            }
        }

        static func of(_ page: PDFPage) -> AnnotationOrder {
            if let prior = objc_getAssociatedObject(page, &key) as? AnnotationOrder { return prior }
            let order = AnnotationOrder(page)
            objc_setAssociatedObject(page, &key, order, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return order
        }

        func slot(of annotation: PDFAnnotation) -> Int? { source.object(forKey: annotation)?.intValue }

        func inherit(_ original: PDFAnnotation, by draft: PDFAnnotation) {
            if let index = source.object(forKey: original) { source.setObject(index, forKey: draft) }
        }

        func hasExplicitBorder(_ annotation: PDFAnnotation) -> Bool? {
            slot(of: annotation).map { explicitBorders.contains($0) }
        }
    }

    /// PDFPage only exposes append and remove. Touch the shortest possible suffix
    /// when inserting an undo object or replacing an edited box in its original slot.
    static func setAnnotationOrder(_ wanted: [PDFAnnotation], on page: PDFPage) {
        let current = page.annotations
        let prefix = zip(current, wanted).prefix { $0 === $1 }.count
        guard prefix < current.count || prefix < wanted.count else { return }
        for ann in current.dropFirst(prefix).reversed() where ann.page === page {
            page.removeAnnotation(ann)
        }
        for ann in wanted.dropFirst(prefix) where ann.page !== page {
            page.addAnnotation(ann)
        }
    }

    /// A full rewrite starts from the document as first opened. That keeps the
    /// original appearance available after a save, delete and undo, and avoids
    /// applying a previously saved image a second time to an already edited file.
    /// Only value data crosses threads. PDFKit objects stay with their owner.
    nonisolated final class ReplaySource: @unchecked Sendable {
        @MainActor private static var key: UInt8 = 0
        private let lock = NSLock()
        private var original: Data?
        private var savedStamp: DiskStamp?
        private var pages: [Int: AnnotationPage] = [:]
        private var rotations: [Int: Int] = [:]
        private var outline: [PDFTOCItem]?

        @MainActor static func of(_ document: PDFDocument) -> ReplaySource {
            if let prior = objc_getAssociatedObject(document, &key) as? ReplaySource { return prior }
            let source = ReplaySource()
            objc_setAssociatedObject(document, &key, source, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return source
        }

        func data(from url: URL) throws -> Data {
            if let original = lock.withLock({ original }) { return original }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }

        /// A direct rewrite (for example an explicit conflict overwrite) does
        /// not participate in replay. Never use an older baseline over it.
        func canReplay(_ url: URL, hasSavedLayers: Bool) -> Bool {
            let (pinned, stamp) = lock.withLock { (original != nil, savedStamp) }
            if !pinned { return !hasSavedLayers }
            return stamp != nil && stamp == DiskStamp(of: url)
        }

        func accumulated(_ plan: BackgroundDocumentMutationPlan) -> BackgroundDocumentMutationPlan {
            lock.withLock {
                BackgroundDocumentMutationPlan(sourceURL: plan.sourceURL, password: plan.password,
                    pageAnnotations: pages.merging(plan.pageAnnotations) { _, new in new },
                    pageRotations: rotations.merging(plan.pageRotations) { _, new in new },
                    outlineItems: plan.outlineItems ?? outline, source: self)
            }
        }

        // Only a successful same-file swap advances the saved document state.
        func committed(_ plan: BackgroundDocumentMutationPlan, startingFrom bytes: Data, stamp: DiskStamp?) {
            lock.withLock {
                if original == nil { original = bytes }
                savedStamp = stamp
                pages.merge(plan.pageAnnotations) { _, new in new }
                rotations.merge(plan.pageRotations) { _, new in new }
                if let items = plan.outlineItems { outline = items }
            }
        }
    }

    nonisolated struct AnnotationPage: Sendable {
        var snapshots: [AnnotationSnapshot] = []
        var slots: [Int?] = []
        var passthrough: [Int: String] = [:]
    }

    nonisolated struct BackgroundDocumentMutationPlan: Sendable {
        let sourceURL: URL
        let password: String?
        let pageAnnotations: [Int: AnnotationPage]
        let pageRotations: [Int: Int]
        let outlineItems: [PDFTOCItem]?
        let source: ReplaySource

        var hasDocumentMutations: Bool {
            !pageAnnotations.isEmpty || !pageRotations.isEmpty || outlineItems != nil
        }

        /// Resolve marks by their position in the unmodified source. The exact
        /// value fallback covers documents created in memory without a pageRef.
        static func apply(_ desired: [AnnotationSnapshot], to page: PDFPage) {
            _ = replay(AnnotationPage(snapshots: desired), on: page)
        }

        static func replay(_ desired: AnnotationPage, on page: PDFPage) -> Bool {
            let original = page.annotations
            var values: [AnnotationSnapshot: [Int]] = [:]
            var available: [Int: AnnotationSnapshot] = [:]
            var result: [Int: PDFAnnotation] = [:]
            var added: [PDFAnnotation] = []
            let reserved = Set(desired.slots.compactMap { $0 })
            for (slot, type) in desired.passthrough {
                guard original.indices.contains(slot), original[slot].type == type else { return false }
                result[slot] = original[slot]
            }
            for i in original.indices.reversed() {
                let ann = original[i]
                if AnnotationSnapshot.isNonInteractivePreserved(ann) {
                    result[i] = ann
                } else if let snapshot = AnnotationSnapshot.capture(from: ann) {
                    available[i] = snapshot
                    if !reserved.contains(i) { values[snapshot, default: []].append(i) }
                }
            }
            for (offset, wanted) in desired.snapshots.enumerated() {
                // PDFKit can append newly added marks to its own CGPDF array.
                // Slots beyond the unmodified array are additions.
                let slot = desired.slots.indices.contains(offset) ? desired.slots[offset] : nil
                let index = slot.flatMap { original.indices.contains($0) ? $0 : nil }
                guard let i = index ?? values[wanted]?.popLast() else {
                    let new = wanted.makePDFAnnotation()
                    added.append(new)
                    continue
                }
                guard let before = available[i], before.subtype == wanted.subtype, result[i] == nil else { return false }
                let ann = original[i]
                if wanted == before {
                    result[i] = ann
                } else if wanted.subtype == "Text" || before.hasPopup {
                    // Updating the existing parent preserves both indirect references.
                    if before.contents != wanted.contents { ann.contents = wanted.contents }
                    if before.bounds != wanted.bounds { ann.bounds = wanted.bounds }
                    if before.color != wanted.color { ann.color = wanted.color.nsColor }
                    if let icon = wanted.icon, before.icon != icon { ann.iconType = icon }
                    if before.userName != wanted.userName { ann.userName = wanted.userName }
                    if before.shouldPrint != wanted.shouldPrint { ann.shouldPrint = wanted.shouldPrint }
                    if before.shouldDisplay != wanted.shouldDisplay { ann.shouldDisplay = wanted.shouldDisplay }
                    ann.modificationDate = wanted.modificationDate
                    result[i] = ann
                } else {
                    result[i] = wanted.makePDFAnnotation()
                }
            }
            let removedPopups = Set(original.indices.compactMap { i -> ObjectIdentifier? in
                guard result[i] == nil, let popup = original[i].popup else { return nil }
                return ObjectIdentifier(popup)
            })
            let ordered = original.indices.compactMap { result[$0] }.filter { !removedPopups.contains(ObjectIdentifier($0)) } + added
            PDFDocumentSaver.setAnnotationOrder(ordered, on: page)
            // PDFKit may attach its own popup when a new sticky note is added.
            let generated = Set(added.compactMap { $0.popup.map(ObjectIdentifier.init) })
            let actual = page.annotations.filter { !generated.contains(ObjectIdentifier($0)) }
            return actual.elementsEqual(ordered, by: { $0 === $1 })
        }

        @MainActor
        static func capture(
            for document: PDFDocument,
            sourceURL: URL,
            password: String?,
            dirtyAnnotationPages: Set<Int>,
            dirtyRotationPages: Set<Int>,
            outlineItems: [PDFTOCItem]?
        ) -> BackgroundDocumentMutationPlan? {
            let source = ReplaySource.of(document)
            guard FileManager.default.fileExists(atPath: sourceURL.path),
                  source.canReplay(sourceURL, hasSavedLayers: PDFImageLayerStore.hasSavedImageLayerEdits(for: document))
            else { return nil }
            var capturedAnnotations: [Int: AnnotationPage] = [:]
            for pageIdx in dirtyAnnotationPages where pageIdx >= 0 && pageIdx < document.pageCount {
                guard let page = document.page(at: pageIdx) else { continue }
                let order = AnnotationOrder.of(page)
                var list = AnnotationPage()
                for ann in page.annotations {
                    if AnnotationSnapshot.isNonInteractivePreserved(ann) { continue }
                    let slot = order.slot(of: ann)
                    guard let snap = AnnotationSnapshot.capture(from: ann) else {
                        guard let slot, let type = ann.type else { return nil }
                        list.passthrough[slot] = type
                        continue
                    }
                    list.slots.append(slot)
                    list.snapshots.append(snap)
                }
                capturedAnnotations[pageIdx] = list
            }
            var capturedRotations: [Int: Int] = [:]
            for pageIdx in dirtyRotationPages where pageIdx >= 0 && pageIdx < document.pageCount {
                if let page = document.page(at: pageIdx) {
                    capturedRotations[pageIdx] = page.rotation
                }
            }
            return BackgroundDocumentMutationPlan(
                sourceURL: sourceURL,
                password: password,
                pageAnnotations: capturedAnnotations,
                pageRotations: capturedRotations,
                outlineItems: outlineItems,
                source: source
            )
        }
    }

    /// A document written to a temporary item, waiting to be checked and swapped into place.
    /// Made on the thread that owns the `PDFDocument`; finished on any thread.
    struct PreparedWrite: @unchecked Sendable {
        fileprivate let url: URL
        fileprivate let name: String
        fileprivate let scratchFolder: URL
        fileprivate let scratchFile: URL
        fileprivate let pageCount: Int
        /// The in-memory document's information entries, read while the document could be touched.
        fileprivate let wantedAttributes: [AnyHashable: Any]?
        fileprivate let reservation: WriteReservation
        fileprivate let expectedStamp: DiskStamp?
        let keepsEarlierVersion: Bool
        fileprivate let removingEncryption: Bool
        fileprivate let validating: ((PDFDocument) -> Bool)?
        fileprivate let imageLayerEdits: [Int: PDFContentStreamEditor.PageEditPlan]
        fileprivate let capturedImageLayerRevisions: [Int: Int]
        fileprivate let activeEditedImageLayerPages: Set<Int>
        /// Non-nil when only figure/text-layer edits (or an unedited Save Copy) need APFS cloning in background.
        fileprivate let cloneSourceURL: URL?
        fileprivate let backgroundMutationPlan: BackgroundDocumentMutationPlan?
        fileprivate let baselineOwner: PDFDocument?
        fileprivate let isSameFileTarget: Bool
        fileprivate let onSwapped: (@Sendable (DiskStamp?) -> Void)?

        var isFullRewrite: Bool { cloneSourceURL == nil }
    }

    enum WriteOutcome: Sendable {
        /// The file was replaced; this is how it looks on disk now.
        case written(DiskStamp?)
        /// A newer save of the same file was started meanwhile, so this older one was dropped.
        case superseded
    }

    /// Each destination orders its own swaps, including publication of the new stamp.
    /// Never wait for a destination while holding the registry lock. Retain its entry
    /// until every outstanding write (including a superseded one) has been dropped.
    nonisolated final class WriteReservation: @unchecked Sendable {
        private final class Destination: @unchecked Sendable {
            var users = 0             // protected by registry
            let lock = NSLock()
            var newest = 0            // protected by lock
        }
        private static let registry = OSAllocatedUnfairLock(initialState: [String: Destination]())
        fileprivate let path: String
        private let destination: Destination
        private let sequence: Int

        init(for url: URL) {
            let key = url.standardizedFileURL.path
            path = key
            let entry = Self.registry.withLock { entries in
                let entry = entries[key] ?? Destination()
                entry.users += 1
                entries[key] = entry
                return entry
            }
            destination = entry
            sequence = entry.lock.withLock {
                entry.newest += 1
                return entry.newest
            }
        }

        deinit {
            Self.registry.withLock { entries in
                destination.users -= 1
                if destination.users == 0 { entries[path] = nil }
            }
        }

        fileprivate func finish(_ swap: () throws -> WriteOutcome) rethrows -> WriteOutcome {
            try destination.lock.withLock {
                guard sequence == destination.newest else { return .superseded }
                return try swap()
            }
        }
    }

    /// Writes `document` to `url` without ever leaving a half-written file at `url`.
    ///
    /// The document is written to a temporary item on the same volume, reopened as a sanity check,
    /// and then exchanged with the destination in one step. Extended attributes of an existing
    /// destination (Finder tags, viewer bookmarks) are kept by the exchange.
    ///
    /// Document information that PDFKit drops on a full rewrite (creation date, producer, custom
    /// entries) is put back before the exchange; see `restoringLostInformation`.
    ///
    /// - Parameter validating: an extra check on the file about to be swapped in, reopened from disk.
    ///   Returning false abandons the save and leaves the destination exactly as it was.
    /// - Parameter onlyIfUnchangedSince: the state the destination was last known to be in. If it is
    ///   different when the swap is about to happen, another app changed the file, and the save is
    ///   refused with `SaveError.changedOnDisk`.
    /// - Parameter removingEncryption: write the file without a password or restrictions. Otherwise a
    ///   document opened from an encrypted file is saved with that file's encryption, even once unlocked.
    @discardableResult
    static func write(
        _ document: PDFDocument,
        to url: URL,
        onlyIfUnchangedSince stamp: DiskStamp? = nil,
        keepingEarlierVersion: Bool = false,
        removingEncryption: Bool = false,
        hasPendingNonFigureEdits: Bool = true,
        validating: ((PDFDocument) -> Bool)? = nil
    ) throws -> DiskStamp? {
        let prepared = try prepareWrite(
            document,
            to: url,
            onlyIfUnchangedSince: stamp,
            keepingEarlierVersion: keepingEarlierVersion,
            removingEncryption: removingEncryption,
            hasPendingNonFigureEdits: hasPendingNonFigureEdits,
            validating: validating
        )
        if case .written(let newStamp) = try completeWrite(prepared) { return newStamp }
        throw SaveError.couldNotWrite(url.lastPathComponent)
    }

    /// First half of a save, to be run where the `PDFDocument` may be used: serializes it to a
    /// temporary item (or prepares a `< 1 ms` snapshot for off-main-thread background serialization).
    static func prepareWrite(
        _ document: PDFDocument,
        to url: URL,
        onlyIfUnchangedSince stamp: DiskStamp? = nil,
        keepingEarlierVersion: Bool = false,
        removingEncryption: Bool = false,
        hasPendingNonFigureEdits: Bool = true,
        backgroundMutationPlan: BackgroundDocumentMutationPlan? = nil,
        validating: ((PDFDocument) -> Bool)? = nil,
        reservation: WriteReservation? = nil,
        onSwapped: (@Sendable (DiskStamp?) -> Void)? = nil
    ) throws -> PreparedWrite {
        let fileManager = FileManager.default
        let name = url.lastPathComponent

        // Never put PDF data into a file of another kind (a presentation or Word file that is
        // being converted for display, for example).
        guard PDFFileIdentifier.isPDF(url) else {
            throw SaveError.notAPDF(name)
        }

        if let reservation, reservation.path != url.standardizedFileURL.path {
            throw SaveError.couldNotWrite(name)
        }

        let liveURL = PDFImageLayerStore.sourceURL(for: document) ?? backgroundMutationPlan?.sourceURL.standardizedFileURL
        let isSameFileTarget = (liveURL == nil || liveURL == url.standardizedFileURL)

        let scratchFolder: URL
        do {
            scratchFolder = try fileManager.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true
            )
        } catch {
            throw SaveError.couldNotReplace(name, underlying: error)
        }

        let scratchFile = scratchFolder.appendingPathComponent(name)
        let hasPendingOutline = PDFOutlineEngine.hasPendingOutlineWrite(on: document) || (backgroundMutationPlan?.outlineItems != nil)
        let canCloneIncrementally = if let plan = backgroundMutationPlan {
            !plan.hasDocumentMutations && !removingEncryption && fileManager.fileExists(atPath: plan.sourceURL.path)
        } else {
            !hasPendingNonFigureEdits
                && !hasPendingOutline
                && !removingEncryption
                && isSameFileTarget
                && fileManager.fileExists(atPath: url.path)
        }
        let captured = PDFImageLayerStore.captureSavePlan(
            for: document,
            forFullRewrite: !canCloneIncrementally
        )

        // Fast path (< 1 ms on @MainActor): when no annotations/rotations/outline need Quartz rewrite,
        // APFS-clone and patch incrementally off @MainActor (works for both live autosave and Save Copy).
        if canCloneIncrementally {
            let cloneSrc = backgroundMutationPlan?.sourceURL ?? url
            return PreparedWrite(
                url: url, name: name, scratchFolder: scratchFolder, scratchFile: scratchFile,
                pageCount: document.pageCount, wantedAttributes: nil,
                reservation: reservation ?? WriteReservation(for: url), expectedStamp: stamp,
                keepsEarlierVersion: keepingEarlierVersion, removingEncryption: false,
                validating: validating,
                imageLayerEdits: captured.editsByPage,
                capturedImageLayerRevisions: captured.capturedRevisions,
                activeEditedImageLayerPages: captured.activeEditedPages,
                cloneSourceURL: cloneSrc,
                backgroundMutationPlan: backgroundMutationPlan,
                baselineOwner: document,
                isSameFileTarget: isSameFileTarget, onSwapped: onSwapped
            )
        }

        // Background full-rewrite path (< 1 ms on @MainActor): defer PDFDocument.write to completeWrite off @MainActor.
        if let plan = backgroundMutationPlan {
            return PreparedWrite(
                url: url, name: name, scratchFolder: scratchFolder, scratchFile: scratchFile,
                pageCount: document.pageCount, wantedAttributes: document.documentAttributes,
                reservation: reservation ?? WriteReservation(for: url), expectedStamp: stamp,
                keepsEarlierVersion: keepingEarlierVersion, removingEncryption: removingEncryption,
                validating: validating,
                imageLayerEdits: captured.editsByPage,
                capturedImageLayerRevisions: captured.capturedRevisions,
                activeEditedImageLayerPages: captured.activeEditedPages,
                cloneSourceURL: nil,
                backgroundMutationPlan: plan,
                baselineOwner: document,
                isSameFileTarget: isSameFileTarget, onSwapped: onSwapped
            )
        }

        // Flush deferred outline preparation right before serializing to disk (avoids layout churn on live interactive edits)
        PDFOutlineEngine.prepareOutlineForWriteIfNeeded(on: document)

        // Normalize Keywords to a single string before Quartz writes so PDFKit emits `/Keywords (...)`
        // instead of a PDF array even when no metadata restoration pass is required.
        normalizeKeywordsAttribute(on: document)

        // PDFKit keeps an opened file's encryption on every save. Asking for an empty user password and
        // no owner password is what makes it write the file unencrypted; links, annotations, the outline
        // and the information dictionary are kept as on any other save (`DocumentSavingTests`).
        let options: [PDFDocumentWriteOption: Any] = removingEncryption ? [.userPasswordOption: ""] : [:]
        let didWrite = NativeFreeTextAnnotation.withOffscreenRendering {
            document.write(to: scratchFile, withOptions: options)
        }
        guard didWrite else {
            try? fileManager.removeItem(at: scratchFolder)
            throw SaveError.couldNotWrite(name)
        }

        return PreparedWrite(
            url: url, name: name, scratchFolder: scratchFolder, scratchFile: scratchFile,
            pageCount: document.pageCount, wantedAttributes: document.documentAttributes,
            reservation: reservation ?? WriteReservation(for: url), expectedStamp: stamp,
            keepsEarlierVersion: keepingEarlierVersion, removingEncryption: removingEncryption,
            validating: validating,
            imageLayerEdits: captured.editsByPage,
            capturedImageLayerRevisions: captured.capturedRevisions,
            activeEditedImageLayerPages: captured.activeEditedPages,
            cloneSourceURL: nil,
            backgroundMutationPlan: nil,
            baselineOwner: document,
            isSameFileTarget: isSameFileTarget, onSwapped: onSwapped
        )
    }

    private static func normalizeKeywordsAttribute(on document: PDFDocument) {
        if var attrs = document.documentAttributes,
           let rawKeywords = attrs[PDFDocumentAttribute.keywordsAttribute],
           !(rawKeywords is String) {
            let list = PDFTOCMarker.keywords(from: rawKeywords)
            if list.isEmpty {
                attrs.removeValue(forKey: PDFDocumentAttribute.keywordsAttribute)
            } else {
                attrs[PDFDocumentAttribute.keywordsAttribute] = PDFTOCMarker.joined(list)
            }
            document.documentAttributes = attrs
        }
    }

    /// Second half of a save, on any thread: patches PDF content streams incrementally (moving/deleting/inserting
    /// figures in place), falls back cleanly if needed, and atomically swaps into place.
    @concurrent
    static func completeWriteInBackground(_ prepared: PreparedWrite) async throws -> WriteOutcome {
        try completeWrite(prepared)
    }

    static func completeWrite(_ prepared: PreparedWrite) throws -> WriteOutcome {
        let fileManager = FileManager.default
        let url = prepared.url
        let name = prepared.name
        let scratchFolder = prepared.scratchFolder
        let scratchFile = prepared.scratchFile
        defer { try? fileManager.removeItem(at: scratchFolder) }

        var replayBytes: Data?
        if let cloneSource = prepared.cloneSourceURL {
            if let expected = prepared.expectedStamp, DiskStamp(of: url) != expected {
                throw SaveError.changedOnDisk(name)
            }
            // No dirty stream pages on the incremental fast path to the SAME file -> leave disk untouched!
            if prepared.imageLayerEdits.isEmpty && prepared.isSameFileTarget {
                if let validating = prepared.validating {
                    guard let existingDoc = PDFDocument(url: url), validating(existingDoc) else {
                        throw SaveError.writtenFileDiffers(name)
                    }
                }
                return try prepared.reservation.finish {
                    if let expected = prepared.expectedStamp, DiskStamp(of: url) != expected {
                        throw SaveError.changedOnDisk(name)
                    }
                    PDFImageLayerStore.markDiskSaveCompleted(
                        for: prepared.baselineOwner,
                        savedURL: url,
                        savedRevisions: prepared.capturedImageLayerRevisions,
                        bakedPagesOnFullRewrite: nil
                    )
                    let unchangedStamp = DiskStamp(of: url)
                    prepared.onSwapped?(unchangedStamp)
                    return .written(unchangedStamp)
                }
            }
            if prepared.isSameFileTarget, let plan = prepared.backgroundMutationPlan {
                replayBytes = try plan.source.data(from: cloneSource)
            }
            do {
                try fileManager.copyItem(at: cloneSource, to: scratchFile)
            } catch {
                throw SaveError.couldNotReplace(name, underlying: error)
            }
        } else if let pending = prepared.backgroundMutationPlan {
            let plan = pending.source.accumulated(pending)
            let bytes = try plan.source.data(from: plan.sourceURL)
            replayBytes = bytes
            guard let bgDoc = PDFDocument(data: bytes) else {
                throw SaveError.couldNotWrite(name)
            }
            if bgDoc.isLocked {
                _ = bgDoc.unlock(withPassword: plan.password ?? "")
            }
            guard !bgDoc.isLocked, bgDoc.pageCount == prepared.pageCount else {
                throw SaveError.couldNotWrite(name)
            }
            for (pageIdx, snapshots) in plan.pageAnnotations {
                guard let bgPage = bgDoc.page(at: pageIdx) else { throw SaveError.couldNotWrite(name) }
                guard BackgroundDocumentMutationPlan.replay(snapshots, on: bgPage) else { throw SaveError.writtenFileDiffers(name) }
            }
            for (pageIdx, rot) in plan.pageRotations {
                bgDoc.page(at: pageIdx)?.rotation = rot
            }
            if let outlineItems = plan.outlineItems {
                _ = PDFOutlineEngine.shared.embedTOC(in: bgDoc, items: outlineItems, prepareForFileWrite: true)
            }
            normalizeKeywordsAttribute(on: bgDoc)
            let options: [PDFDocumentWriteOption: Any] = prepared.removingEncryption ? [.userPasswordOption: ""] : [:]
            let didWrite = NativeFreeTextAnnotation.withOffscreenRendering {
                bgDoc.write(to: scratchFile, withOptions: options)
            }
            guard didWrite else {
                throw SaveError.couldNotWrite(name)
            }
        }

        let initialSize = (try? fileManager.attributesOfItem(atPath: scratchFile.path)[.size] as? Int64) ?? 0
        guard initialSize > 0 else {
            throw SaveError.writtenFileIsUnreadable(name)
        }

        var fileToSwapIn = scratchFile
        var initialCheck: PDFDocument?
        var writtenDocument: PDFDocument?

        if prepared.cloneSourceURL == nil {
            try PDFKitSaveRepair.normalize(scratchFile)
            guard let opened = PDFDocument(url: scratchFile),
                  opened.pageCount == prepared.pageCount else {
                throw SaveError.writtenFileIsUnreadable(name)
            }
            initialCheck = opened
            writtenDocument = opened
        }

        // Compute any document information lost during the first Quartz write (CreationDate, Producer,
        // custom keys like Company, Keywords). For unencrypted PDFs we append a ~300-byte incremental
        // `/Info` object in the SAME pass as any image-layer updates instead of rewriting the whole PDF twice.
        let lostInfoAttributes: [AnyHashable: Any]? = if prepared.cloneSourceURL == nil, let opened = initialCheck {
            mergedInformationIfLost(wanting: prepared.wantedAttributes, into: opened)
        } else {
            nil
        }
        var infoRestoredViaFullRewrite = false
        let requiresEncryptedInfoRewrite = (lostInfoAttributes != nil && (initialCheck?.isEncrypted == true) && !prepared.removingEncryption)

        if requiresEncryptedInfoRewrite, let opened = initialCheck, let mergedInfo = lostInfoAttributes {
            opened.documentAttributes = mergedInfo
            if let rewritten = rewriteForMetadataRestoration(
                opened,
                scratchFolder: scratchFolder,
                name: name,
                removingEncryption: prepared.removingEncryption
            ) {
                fileToSwapIn = rewritten.file
                writtenDocument = rewritten.document
                infoRestoredViaFullRewrite = true
            }
        }

        let pagesToPatch = Set(prepared.imageLayerEdits.keys)

        // Isolate post-rewrite baselines in a temporary owner until the atomic disk swap actually succeeds
        // AND targets the same live document URL (so failed saves and Save a Copy never poison live baselines).
        var stagingBaselineOwner: NSObject?
        if prepared.cloneSourceURL == nil, prepared.baselineOwner != nil {
            let staging = NSObject()
            stagingBaselineOwner = staging
            if !pagesToPatch.isEmpty,
               let rewrittenData = try? Data(contentsOf: fileToSwapIn, options: .mappedIfSafe) {
                PDFContentStreamEditor.ensureBaselines(
                    forPages: pagesToPatch,
                    from: rewrittenData,
                    baselineOwner: staging,
                    overwriteExisting: true
                )
            }
        }
        defer {
            if let staging = stagingBaselineOwner {
                PDFContentStreamEditor.clearBaselines(for: staging)
            }
        }

        let activePatchOwner: AnyObject? = prepared.cloneSourceURL == nil
            ? stagingBaselineOwner
            : prepared.baselineOwner
        let incrementalInfoPatch: [AnyHashable: Any]? = infoRestoredViaFullRewrite ? nil : lostInfoAttributes
        let hasPendingStreamWork = !prepared.imageLayerEdits.isEmpty
        let hasIncrementalWork = hasPendingStreamWork || (incrementalInfoPatch != nil)

        if hasIncrementalWork {
            let applied = PDFContentStreamEditor.applyIncrementalUpdates(
                editsByPage: prepared.imageLayerEdits,
                infoAttributes: incrementalInfoPatch,
                toFileAt: fileToSwapIn,
                baselineOwner: activePatchOwner,
                verifyAfterWrite: false
            )
            if applied {
                let verifyHandle = activePatchOwner.map { PDFContentStreamEditor.documentCache(for: $0) }
                guard let finalCheck = PDFDocument(url: fileToSwapIn),
                      finalCheck.pageCount == prepared.pageCount,
                      PDFContentStreamEditor.verifyPatchedStreams(in: fileToSwapIn, pageIndices: pagesToPatch, cacheHandle: verifyHandle) else {
                    log.error("Post-write stream integrity check failed")
                    throw SaveError.writtenFileIsUnreadable(name)
                }
                writtenDocument = finalCheck
            } else if !hasPendingStreamWork, let opened = initialCheck, let mergedInfo = incrementalInfoPatch {
                // Metadata-only incremental patch could not parse this PDF structure; fall back cleanly.
                opened.documentAttributes = mergedInfo
                if let rewritten = rewriteForMetadataRestoration(
                    opened,
                    scratchFolder: scratchFolder,
                    name: name,
                    removingEncryption: prepared.removingEncryption
                ) {
                    fileToSwapIn = rewritten.file
                    writtenDocument = rewritten.document
                } else {
                    log.notice("Saved without restoring document information")
                }
            } else {
                log.error("Incremental image layer patch failed")
                throw SaveError.couldNotWrite(name)
            }
        }

        guard let verifiedDocument = writtenDocument ?? PDFDocument(url: fileToSwapIn),
              verifiedDocument.pageCount == prepared.pageCount else {
            throw SaveError.writtenFileIsUnreadable(name)
        }
        if let validating = prepared.validating, !validating(verifiedDocument) {
            throw SaveError.writtenFileDiffers(name)
        }

        // Keep backup and version I/O outside the destination's swap lock.
        if let expected = prepared.expectedStamp, DiskStamp(of: url) != expected {
            throw SaveError.changedOnDisk(name)
        }
        if prepared.keepsEarlierVersion {
            ensureSessionOriginalBackup(of: url)
            keepBackup(of: url)
            preserveCurrentVersion(of: url)
        }

        return try prepared.reservation.finish {
            if let expected = prepared.expectedStamp, DiskStamp(of: url) != expected {
                throw SaveError.changedOnDisk(name)
            }

            var coordinationError: NSError?
            var replaceError: Error?
            var finalStamp: DiskStamp?
            var conflict = false
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: url, options: .forReplacing, error: &coordinationError
            ) { coordinatedURL in
                // The accessor can run long after the preflight. Recheck while we
                // own the coordinated write, including deletion by a waiting peer.
                if let expected = prepared.expectedStamp, DiskStamp(of: coordinatedURL) != expected {
                    conflict = true
                    return
                }
                do {
                    if fileManager.fileExists(atPath: coordinatedURL.path) {
                        _ = try fileManager.replaceItemAt(coordinatedURL, withItemAt: fileToSwapIn)
                    } else {
                        try fileManager.moveItem(at: fileToSwapIn, to: coordinatedURL)
                    }
                    finalStamp = DiskStamp(of: coordinatedURL)
                } catch {
                    replaceError = error
                }
            }

            if conflict { throw SaveError.changedOnDisk(name) }
            if let error = replaceError ?? coordinationError {
                log.error("Could not swap in saved PDF")
                throw SaveError.couldNotReplace(name, underlying: error)
            }
            if prepared.isSameFileTarget {
                if prepared.isFullRewrite, let liveOwner = prepared.baselineOwner, let staging = stagingBaselineOwner {
                    PDFContentStreamEditor.replaceBaselines(for: liveOwner, withFrom: staging)
                }
                PDFImageLayerStore.markDiskSaveCompleted(
                    for: prepared.baselineOwner,
                    savedURL: url,
                    savedRevisions: prepared.capturedImageLayerRevisions,
                    bakedPagesOnFullRewrite: prepared.isFullRewrite ? prepared.activeEditedImageLayerPages : nil
                )
            }
            if prepared.isSameFileTarget, let plan = prepared.backgroundMutationPlan, let replayBytes {
                plan.source.committed(plan, startingFrom: replayBytes, stamp: finalStamp)
            }
            prepared.onSwapped?(finalStamp)
            return .written(finalStamp)
        }
    }

    // MARK: - Document information

    /// Entries that legitimately differ between the document in memory and a file just written.
    private static let informationKeysNotCompared: Set<String> = ["ModDate"]
    private static let keywordKeys: Set<String> = [PDFDocumentAttribute.keywordsAttribute.rawValue, "AAPL:Keywords"]

    private static func informationKey(_ key: AnyHashable) -> String? {
        (key.base as? String) ?? (key.base as? PDFDocumentAttribute)?.rawValue
    }

    private static func rewriteForMetadataRestoration(
        _ initialCheck: PDFDocument,
        scratchFolder: URL,
        name: String,
        removingEncryption: Bool
    ) -> (file: URL, document: PDFDocument)? {
        let fileManager = FileManager.default
        let finalFolder = scratchFolder.appendingPathComponent("final", isDirectory: true)
        let finalFile = finalFolder.appendingPathComponent(name)
        do {
            try fileManager.createDirectory(at: finalFolder, withIntermediateDirectories: true)
        } catch {
            log.notice("Could not create final save directory")
            return nil
        }
        guard fileManager.fileExists(atPath: finalFolder.path) else { return nil }
        let options: [PDFDocumentWriteOption: Any] = removingEncryption ? [.userPasswordOption: ""] : [:]
        let wroteFinal = NativeFreeTextAnnotation.withOffscreenRendering {
            initialCheck.write(to: finalFile, withOptions: options)
        }
        if wroteFinal, (try? PDFKitSaveRepair.normalize(finalFile)) != nil,
           let recheck = PDFDocument(url: finalFile),
           recheck.pageCount == initialCheck.pageCount,
           PDFTOCMarker.outlineItems(of: recheck).count == PDFTOCMarker.outlineItems(of: initialCheck).count {
            return (finalFile, recheck)
        }
        return nil
    }

    /// Computes a merged document information dictionary when any entry was lost or altered during
    /// Quartz's write. Returns `nil` if all attributes already match.
    private static func mergedInformationIfLost(
        wanting wanted: [AnyHashable: Any]?,
        into written: PDFDocument
    ) -> [AnyHashable: Any]? {
        guard let wanted, !wanted.isEmpty else { return nil }
        let present = written.documentAttributes ?? [:]

        var merged = present
        var somethingWasLost = false
        for (key, value) in wanted {
            guard let keyName = informationKey(key), !informationKeysNotCompared.contains(keyName) else { continue }
            // Skip redundant restoration when both the original and rewritten Producer are Quartz PDFContext strings.
            if keyName == "Producer",
               let s = value as? String, s.contains("Quartz PDFContext"),
               let existingStr = present[key] as? String, existingStr.contains("Quartz PDFContext") {
                continue
            }
            if keywordKeys.contains(keyName) {
                if PDFTOCMarker.keywords(from: present[key]) != PDFTOCMarker.keywords(from: value) {
                    merged[key] = value
                    somethingWasLost = true
                }
            } else if let existing = present[key], (existing as AnyObject).isEqual(value) {
                continue
            } else {
                merged[key] = value
                somethingWasLost = true
            }
        }
        guard somethingWasLost else { return nil }

        // Keywords always go out as one string: an array is written as a PDF array on an ordinary save.
        let keywords = PDFTOCMarker.keywords(from: merged[PDFDocumentAttribute.keywordsAttribute])
        if !keywords.isEmpty {
            merged[PDFDocumentAttribute.keywordsAttribute] = PDFTOCMarker.joined(keywords)
        }
        return merged
    }
}
