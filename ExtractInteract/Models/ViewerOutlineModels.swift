//
//  ViewerOutlineModels.swift
//  ExtractInteract
//
//  Outline tree and sidebar mode used by the document viewer.
//

import SwiftUI
import PDFKit
import AppKit
import UniformTypeIdentifiers
import os

// MARK: - Outline Model for Sidebar
struct TOCItemNode: Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var pageIndex: Int?
    var level: Int = 0
    var destinationPoint: CGPoint? = nil
    var children: [TOCItemNode] = []
    
    init(id: UUID = UUID(), title: String, pageIndex: Int? = nil, level: Int = 0, destinationPoint: CGPoint? = nil, children: [TOCItemNode] = []) {
        self.id = id
        self.title = title
        self.pageIndex = pageIndex
        self.level = level
        self.destinationPoint = destinationPoint
        self.children = children
    }
}

enum ViewerSidebarMode: String, CaseIterable, Identifiable {
    case thumbnails = "Thumbnails"
    case outline = "Outline"
    case notes = "Notes"
    case results = "Results"
    
    var id: String { rawValue }
    var iconName: String {
        switch self {
        case .thumbnails: return "square.grid.2x2"
        case .outline: return "list.bullet.indent"
        case .notes: return "note.text"
        case .results: return "text.magnifyingglass"
        }
    }
}


// MARK: - Helper Extension for OutlineGroup
extension TOCItemNode {
    var childrenOptional: [TOCItemNode]? {
        children.isEmpty ? nil : children
    }

    static func adjustLevels(of node: inout TOCItemNode, to newLevel: Int) {
        node.level = max(0, newLevel)
        for i in node.children.indices {
            adjustLevels(of: &node.children[i], to: node.level + 1)
        }
    }

    @discardableResult
    static func promote(nodeId: UUID, in list: inout [TOCItemNode]) -> Bool {
        for i in 0..<list.count {
            if let childIdx = list[i].children.firstIndex(where: { $0.id == nodeId }) {
                var promoted = list[i].children.remove(at: childIdx)
                adjustLevels(of: &promoted, to: list[i].level)
                list.insert(promoted, at: i + 1)
                return true
            }
            if promote(nodeId: nodeId, in: &list[i].children) {
                return true
            }
        }
        return false
    }

    @discardableResult
    static func demote(nodeId: UUID, in list: inout [TOCItemNode]) -> Bool {
        if let idx = list.firstIndex(where: { $0.id == nodeId }) {
            guard idx > 0 else { return false }
            var nodeToDemote = list.remove(at: idx)
            adjustLevels(of: &nodeToDemote, to: list[idx - 1].level + 1)
            list[idx - 1].children.append(nodeToDemote)
            return true
        }
        for i in 0..<list.count {
            if demote(nodeId: nodeId, in: &list[i].children) {
                return true
            }
        }
        return false
    }
}
