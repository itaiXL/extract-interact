//
//  ViewerDocumentState.swift
//  ExtractInteract
//
//  Small per-document viewer state (bookmarks, last page, view settings) stored as an extended
//  attribute on the PDF itself, so it follows the file when it is renamed, moved or copied.
//

import Foundation
import os

private let log = Logger(subsystem: "app.extractinteract.ExtractInteract", category: "ViewerDocumentState")

struct ViewerDocumentState: Codable, Equatable {
    /// Zero-based page indices, kept sorted.
    var bookmarkedPages: [Int] = []

    // Where the reader left off and how the window was set up. All optional: nil means "use the default",
    // and files written by earlier versions simply do not have these.
    var lastPageIndex: Int? = nil
    var isContinuousScroll: Bool? = nil
    var isSidebarVisible: Bool? = nil
    var sidebarMode: String? = nil
    var showsFigureBoxes: Bool? = nil
    var showsTextBlocks: Bool? = nil

    /// True when there is nothing worth storing on the file.
    var isEmpty: Bool { self == ViewerDocumentState() }
}

enum ViewerDocumentStateStore {
    /// The `#S` suffix marks the attribute as syncable, so iCloud Drive carries it along.
    static let attributeName = "app.extractinteract.viewer-state#S"

    enum StoreError: LocalizedError {
        case couldNotWrite(String)

        var errorDescription: String? {
            switch self {
            case .couldNotWrite(let reason): return "Viewer state could not be stored on the file: \(reason)"
            }
        }
    }

    static func load(for url: URL) -> ViewerDocumentState {
        let path = url.path
        let size = getxattr(path, attributeName, nil, 0, 0, 0)
        guard size > 0 else { return ViewerDocumentState() }

        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { buffer in
            getxattr(path, attributeName, buffer.baseAddress, size, 0, 0)
        }
        guard read == size, let state = try? JSONDecoder().decode(ViewerDocumentState.self, from: data) else {
            log.warning("Ignoring unreadable viewer state")
            return ViewerDocumentState()
        }
        return state
    }

    /// Stores the state on the file, or removes the attribute when there is nothing to remember.
    static func save(_ state: ViewerDocumentState, for url: URL) throws {
        let path = url.path

        if state.isEmpty {
            if removexattr(path, attributeName, 0) != 0, errno != ENOATTR {
                throw StoreError.couldNotWrite(String(cString: strerror(errno)))
            }
            return
        }

        var normalized = state
        normalized.bookmarkedPages = Array(Set(state.bookmarkedPages)).sorted()
        let data = try JSONEncoder().encode(normalized)
        let result = data.withUnsafeBytes { buffer in
            setxattr(path, attributeName, buffer.baseAddress, data.count, 0, 0)
        }
        if result != 0 {
            throw StoreError.couldNotWrite(String(cString: strerror(errno)))
        }
    }
}
