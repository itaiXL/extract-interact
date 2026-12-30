import Foundation
import UniformTypeIdentifiers

/// Identifies PDF files cleanly across all app entry points, including valid PDFs saved without a `.pdf` extension
/// (checks `.pdf` extension, UTType conformance, and the ISO 32000-1 §7.5.2 `%PDF-` header signature in the first 1024 bytes).
nonisolated enum PDFFileIdentifier {
    private static let pdfHeaderMagic = Data("%PDF-".utf8)

    nonisolated static func isPDF(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.pathExtension.lowercased() == "pdf" { return true }
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           type.conforms(to: .pdf) {
            return true
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024), !head.isEmpty else { return false }
        return head.range(of: pdfHeaderMagic) != nil
    }
}
