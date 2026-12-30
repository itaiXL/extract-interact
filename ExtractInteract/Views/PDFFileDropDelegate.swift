import SwiftUI
import UniformTypeIdentifiers

// MARK: - Universal PDF File Drop Delegate
struct PDFFileDropDelegate: DropDelegate {
    var onDropURL: (URL) -> Void
    var isTargeted: Binding<Bool>? = nil

    func validateDrop(info: DropInfo) -> Bool {
        return info.hasItemsConforming(to: [.fileURL, .pdf, .data, .item])
    }

    func dropEntered(info: DropInfo) {
        isTargeted?.wrappedValue = true
    }

    func dropExited(info: DropInfo) {
        isTargeted?.wrappedValue = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted?.wrappedValue = false

        let providers = info.itemProviders(for: [.fileURL, .pdf, .data, .item])
        guard !providers.isEmpty else { return false }

        final nonisolated class DropCollector: @unchecked Sendable {
            private let lock = NSLock()
            var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
        }

        let collector = DropCollector()
        let group = DispatchGroup()

        for provider in providers {
            group.enter()
            Self.loadURL(from: provider) { url in
                if let url { collector.append(url) }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            var accepted: [URL] = []
            var rejected: [URL] = []
            var seen = Set<URL>()
            for raw in collector.urls {
                let std = raw.standardizedFileURL
                guard seen.insert(std).inserted else { continue }
                if Self.isPDF(std) {
                    accepted.append(std)
                } else {
                    rejected.append(std)
                }
            }
            if let first = accepted.first {
                self.onDropURL(first)
                for extra in accepted.dropFirst() {
                    PDFDocumentWindowManager.shared.openViewer(for: extra)
                }
            }
            if !rejected.isEmpty {
                AppDelegate.reportUnopenable(rejected)
            }
        }
        return true
    }

    private nonisolated static func loadURL(from provider: NSItemProvider, completion: @escaping @Sendable (URL?) -> Void) {
        nonisolated(unsafe) let safeProvider = provider
        if safeProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            safeProvider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = extractCandidateURL(from: item) {
                    completion(url)
                    return
                }
                fallbackLoad(provider: safeProvider, completion: completion)
            }
            return
        }
        if safeProvider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            safeProvider.loadItem(forTypeIdentifier: UTType.pdf.identifier, options: nil) { item, _ in
                if let url = extractCandidateURL(from: item) {
                    completion(url)
                    return
                }
                fallbackLoad(provider: safeProvider, completion: completion)
            }
            return
        }
        fallbackLoad(provider: safeProvider, completion: completion)
    }

    private nonisolated static func fallbackLoad(provider: NSItemProvider, completion: @escaping @Sendable (URL?) -> Void) {
        nonisolated(unsafe) let safeProvider = provider
        if safeProvider.canLoadObject(ofClass: URL.self) {
            _ = safeProvider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    completion(url)
                    return
                }
                safeProvider.loadItem(forTypeIdentifier: UTType.item.identifier, options: nil) { item, _ in
                    completion(extractCandidateURL(from: item))
                }
            }
            return
        }
        safeProvider.loadItem(forTypeIdentifier: UTType.item.identifier, options: nil) { item, _ in
            completion(extractCandidateURL(from: item))
        }
    }

    private nonisolated static func extractCandidateURL(from item: Any?) -> URL? {
        guard let item else { return nil }
        if let url = item as? URL {
            return url.isFileURL ? url : nil
        }
        if let nsURL = item as? NSURL {
            let u = nsURL as URL
            return u.isFileURL ? u : nil
        }
        if let data = item as? Data {
            if let decoded = URL(dataRepresentation: data, relativeTo: nil), decoded.isFileURL {
                return decoded
            }
            if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                let candidate = URL(string: str) ?? URL(fileURLWithPath: str)
                if candidate.isFileURL && FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        if let str = item as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = URL(string: trimmed) ?? URL(fileURLWithPath: trimmed)
            if candidate.isFileURL && FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    nonisolated static func extractValidPDFURL(from item: Any?) -> URL? {
        guard let url = extractCandidateURL(from: item), isPDF(url) else { return nil }
        return url
    }

    nonisolated static func isPDF(_ url: URL) -> Bool {
        PDFFileIdentifier.isPDF(url)
    }
}
