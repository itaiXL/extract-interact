//
//  OutputNaming.swift
//  ExtractInteract
//
//  One rule for naming files the app creates: never replace something that is already there.
//

import Foundation

nonisolated enum OutputNaming {
    /// `desired` itself when nothing is there, otherwise the same name with " 2", " 3", … before the
    /// extension ("Lecture (OCR).pdf", "Lecture (OCR) 2.pdf").
    ///
    /// Use it for every result the app writes unless the user has explicitly chosen to replace a file.
    /// The check and the later write are not one step, so it is not a guard against another process
    /// creating the same name in between.
    static func availableURL(for desired: URL, fileManager: FileManager = .default) -> URL {
        guard fileManager.fileExists(atPath: desired.path) else { return desired }
        let folder = desired.deletingLastPathComponent()
        let base = desired.deletingPathExtension().lastPathComponent
        let ext = desired.pathExtension
        var number = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }
}
