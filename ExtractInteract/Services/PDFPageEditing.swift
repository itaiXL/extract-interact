//
//  PDFPageEditing.swift
//  ExtractInteract
//
//  Changes to a document's page list (delete, move, export one page) and the bookkeeping that
//  goes with them. Everything that is stored by page number has to follow the pages.
//

import Foundation
import PDFKit

enum PDFPageEditing {

    /// Deletes one page. A document always keeps at least one page.
    @discardableResult
    static func deletePage(at index: Int, in document: PDFDocument) -> Bool {
        guard document.pageCount > 1, index >= 0, index < document.pageCount else { return false }
        document.removePage(at: index)
        return true
    }

    /// Moves a page so that it ends up at `destination` (an index in the resulting order).
    @discardableResult
    static func movePage(from source: Int, to destination: Int, in document: PDFDocument) -> Bool {
        let count = document.pageCount
        guard source >= 0, source < count, destination >= 0, destination < count, source != destination,
              let page = document.page(at: source) else { return false }
        document.removePage(at: source)
        document.insert(page, at: destination)
        return true
    }

    /// Where a set of page numbers (bookmarks, for example) points after a page was deleted.
    static func indices(_ indices: Set<Int>, afterDeleting deleted: Int) -> Set<Int> {
        Set(indices.compactMap { index in
            if index == deleted { return nil }
            return index > deleted ? index - 1 : index
        })
    }

    /// Where a set of page numbers points after a page was moved from `source` to `destination`.
    static func indices(_ indices: Set<Int>, afterMovingFrom source: Int, to destination: Int) -> Set<Int> {
        Set(indices.map { index(of: $0, afterMovingFrom: source, to: destination) })
    }

    /// Where one page ends up after a page was moved from `source` to `destination`.
    static func index(of index: Int, afterMovingFrom source: Int, to destination: Int) -> Int {
        if index == source { return destination }
        if source < destination, index > source, index <= destination { return index - 1 }
        if source > destination, index >= destination, index < source { return index + 1 }
        return index
    }

    /// A one-page PDF containing a copy of `page`, for exporting or dragging a single page out.
    static func singlePageData(for page: PDFPage) -> Data? {
        // Both copying the page and serializing it can request an annotation
        // appearance with its origin translated to zero, just like a screen tile.
        NativeFreeTextAnnotation.withOffscreenRendering {
            guard let copy = page.copy() as? PDFPage else { return nil }
            let single = PDFDocument()
            single.insert(copy, at: 0)
            return single.dataRepresentation()
        }
    }
}
