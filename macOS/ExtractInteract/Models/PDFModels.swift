import Foundation
import CoreGraphics

/// Status update emitted during chunked Apple Vision PDF OCR processing.
nonisolated struct PDFBatchProgress: Sendable {
    let currentPage: Int
    let totalPages: Int
    let currentBatch: Int
    let totalBatches: Int
    let statusMessage: String

    var fraction: Double {
        guard totalPages > 0 else { return 0.0 }
        return min(max(Double(currentPage) / Double(totalPages), 0.0), 1.0)
    }

    init(currentPage: Int, totalPages: Int, currentBatch: Int, totalBatches: Int, statusMessage: String) {
        self.currentPage = currentPage
        self.totalPages = totalPages
        self.currentBatch = currentBatch
        self.totalBatches = totalBatches
        self.statusMessage = statusMessage
    }
}

/// A structured item representing a bookmark / outline entry in a PDF.
nonisolated struct PDFTOCItem: Identifiable, Hashable, Codable, Sendable {
    var id: UUID = UUID()
    var title: String
    var pageNumber: Int
    var level: Int

    init(id: UUID = UUID(), title: String, pageNumber: Int, level: Int = 0) {
        self.id = id
        self.title = title
        self.pageNumber = pageNumber
        self.level = level
    }
}

/// N-Up layout configuration for lecture slides.
nonisolated enum NUpLayout: String, CaseIterable, Identifiable, Sendable {
    case oneByOne = "1 Slide per Page (Full Slide / Un-Handout)"
    case twoByOne = "2 Slides per Page (2×1)"
    case twoWithNotes = "2 Slides + Note Lines (Cornell Handout)"
    case twoByTwo = "4 Slides per Page (2×2)"
    case threeByTwo = "6 Slides per Page (3×2)"

    var id: String { rawValue }

    var rows: Int {
        switch self {
        case .oneByOne: return 1
        case .twoByOne, .twoWithNotes, .twoByTwo: return 2
        case .threeByTwo: return 3
        }
    }

    var columns: Int {
        switch self {
        case .oneByOne, .twoByOne, .twoWithNotes: return 1
        case .twoByTwo, .threeByTwo: return 2
        }
    }

    var hasNoteLines: Bool {
        self == .twoWithNotes
    }

    var slidesPerPage: Int {
        rows * columns
    }

    var shortName: String {
        switch self {
        case .oneByOne: return "1x1"
        case .twoByOne: return "2x1"
        case .twoWithNotes: return "2x1-notes"
        case .twoByTwo: return "2x2"
        case .threeByTwo: return "3x2"
        }
    }
}

/// Native Apple Silicon Vision OCR engines.
nonisolated enum PDFOCREngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case visionEnhanced = "vision-enhanced"
    case visionStandard = "vision"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .visionEnhanced: return "Apple Vision (Enhanced)"
        case .visionStandard: return "Apple Vision (Standard)"
        }
    }
}

/// The result of a searchable PDF OCR operation.
nonisolated struct PDFOCRResult: Sendable {
    let outputURL: URL
    let engineUsed: PDFOCREngine

    init(outputURL: URL, engineUsed: PDFOCREngine) {
        self.outputURL = outputURL
        self.engineUsed = engineUsed
    }
}

/// Native Quartz/PDFKit processing errors.
nonisolated enum PDFEngineError: LocalizedError {
    case unsupportedFormat(String)
    case unreadableDocument(String)
    case lockedDocument(String)
    case outputCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return "Only PDF files are supported (received .\(ext))."
        case .unreadableDocument(let message):
            return message
        case .lockedDocument(let name):
            return "“\(name)” is password-protected or locked."
        case .outputCreationFailed(let message):
            return message
        }
    }
}
