import Foundation
import AppKit
@preconcurrency import Vision
import CoreImage
import os

/// Structured result of recognized text with exact geometry.
nonisolated public struct RecognizedTextElement: Sendable {
    public let text: String
    /// Normalized coordinates (0.0 to 1.0) with origin at TOP-LEFT
    public let normalizedRect: CGRect
    public let confidence: Float

    public init(text: String, normalizedRect: CGRect, confidence: Float = 1.0) {
        self.text = text
        self.normalizedRect = normalizedRect
        self.confidence = confidence
    }
}

/// Apple Silicon Native Neural Engine Vision OCR Manager.
/// Strictly on-demand: Only executes when explicitly requested by user action.
nonisolated public final class VisionOCRManager: @unchecked Sendable {
    public static let shared = VisionOCRManager()
    private init() {}

    private static var ciContext: CIContext { HardwareProfile.sharedMetalCIContext }
    private static let preferredLanguages = ["en-US", "hu-HU", "de-DE", "fr-FR", "es-ES", "he-IL", "ar-SA"]

    private static func resolvedRecognitionLanguages() -> [String] {
        let probe = VNRecognizeTextRequest()
        probe.recognitionLevel = .accurate
        guard let supported = try? probe.supportedRecognitionLanguages() else {
            return ["en-US", "hu-HU", "de-DE", "fr-FR", "es-ES"]
        }
        let filtered = preferredLanguages.filter { supported.contains($0) }
        return filtered.isEmpty ? ["en-US"] : filtered
    }

    private static func cgImage(from image: NSImage) -> CGImage? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
           let cg = rep.cgImage {
            return cg
        }
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData) else {
            return nil
        }
        return bitmap.cgImage
    }

    /// Performs offline on-demand text recognition using Apple's Vision framework (VNRecognizeTextRequest).
    /// Executes directly on Apple Neural Engine / GPU with zero external network or Python dependencies.
    public func recognizeText(in image: NSImage) async -> String? {
        guard let cgImage = Self.cgImage(from: image) else {
            return nil
        }
        return await recognizeText(in: cgImage)
    }

    /// Performs offline on-demand text recognition on a CGImage, returning joined text string.
    public func recognizeText(in cgImage: CGImage) async -> String? {
        let elements = await recognizeTextElements(in: cgImage)
        guard !elements.isEmpty else { return nil }
        return elements.map(\.text).joined(separator: "\n")
    }

    /// Recognizes text elements with their exact normalized top-left bounding boxes from an NSImage.
    public func recognizeTextElements(in image: NSImage, enhanced: Bool = false) async -> [RecognizedTextElement] {
        guard let cgImage = Self.cgImage(from: image) else {
            return []
        }
        return await recognizeTextElements(in: cgImage, enhanced: enhanced)
    }

    /// Recognizes text elements with their exact normalized top-left bounding boxes from a CGImage.
    public func recognizeTextElements(in cgImage: CGImage, enhanced: Bool = false) async -> [RecognizedTextElement] {
        let langs = Self.resolvedRecognitionLanguages()
        return await withCheckedContinuation { continuation in
            let resumedLock = OSAllocatedUnfairLock(initialState: false)
            func resumeOnce(_ result: [RecognizedTextElement]) {
                let shouldResume = resumedLock.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: result)
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest { request, error in
                    guard error == nil,
                          let observations = request.results as? [VNRecognizedTextObservation] else {
                        resumeOnce([])
                        return
                    }

                    var elements: [RecognizedTextElement] = []
                    for observation in observations {
                        guard let candidate = observation.topCandidates(1).first else { continue }
                        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }

                        let b = observation.boundingBox
                        // Vision uses bottom-left origin; convert to top-left origin
                        let topLeftRect = CGRect(
                            x: b.origin.x,
                            y: 1.0 - (b.origin.y + b.size.height),
                            width: b.size.width,
                            height: b.size.height
                        )
                        elements.append(RecognizedTextElement(
                            text: text,
                            normalizedRect: topLeftRect,
                            confidence: candidate.confidence
                        ))
                    }
                    
                    // Pass 2: Color-adaptive enhancement (only needed if Pass 1 found few elements or low confidence)
                    let avgConfidence = elements.isEmpty ? Float(0) : (elements.map(\.confidence).reduce(0, +) / Float(elements.count))
                    let shouldRunColorPasses = enhanced && (elements.count < 3 || avgConfidence < 0.92)
                    if shouldRunColorPasses {
                        let ciImage = CIImage(cgImage: cgImage)
                        func extractChannel(r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage? {
                            guard let f = CIFilter(name: "CIColorMatrix") else { return nil }
                            f.setValue(ciImage, forKey: kCIInputImageKey)
                            f.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputRVector")
                            f.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputGVector")
                            f.setValue(CIVector(x: r, y: g, z: b, w: 0), forKey: "inputBVector")
                            return f.outputImage
                        }
                        
                        if let rImg = extractChannel(r: 1, g: 0, b: 0),
                           let gImg = extractChannel(r: 0, g: 1, b: 0),
                           let bImg = extractChannel(r: 0, g: 0, b: 1) {
                            
                            var enhancedCGImages: [CGImage] = []
                            
                            // 1. Lighten Blend (max(R, G, B)) - Excellent for dark text on colored/highlighted backgrounds
                            if let blend1 = CIFilter(name: "CILightenBlendMode"),
                               let blend2 = CIFilter(name: "CILightenBlendMode") {
                                blend1.setValue(rImg, forKey: kCIInputImageKey)
                                blend1.setValue(gImg, forKey: kCIInputBackgroundImageKey)
                                if let b1Out = blend1.outputImage {
                                    blend2.setValue(b1Out, forKey: kCIInputImageKey)
                                    blend2.setValue(bImg, forKey: kCIInputBackgroundImageKey)
                                    if let outCI = blend2.outputImage,
                                       let filteredCG = Self.ciContext.createCGImage(outCI, from: outCI.extent) {
                                        enhancedCGImages.append(filteredCG)
                                    }
                                }
                            }
                            
                            // 2. Darken Blend (min(R, G, B)) - Critical for white/light text on colored banners (e.g. red warnings, badges)
                            if let dBlend1 = CIFilter(name: "CIDarkenBlendMode"),
                               let dBlend2 = CIFilter(name: "CIDarkenBlendMode") {
                                dBlend1.setValue(rImg, forKey: kCIInputImageKey)
                                dBlend1.setValue(gImg, forKey: kCIInputBackgroundImageKey)
                                if let d1Out = dBlend1.outputImage {
                                    dBlend2.setValue(d1Out, forKey: kCIInputImageKey)
                                    dBlend2.setValue(bImg, forKey: kCIInputBackgroundImageKey)
                                    if let outDarkCI = dBlend2.outputImage,
                                       let darkCG = Self.ciContext.createCGImage(outDarkCI, from: outDarkCI.extent) {
                                        enhancedCGImages.append(darkCG)
                                    }
                                }
                            }
                            
                            for enhancedCG in enhancedCGImages {
                                var pass2Elements: [RecognizedTextElement] = []
                                let req2 = VNRecognizeTextRequest { r2, _ in
                                    let res2 = r2.results as? [VNRecognizedTextObservation] ?? []
                                    for o in res2 {
                                        guard let candidate = o.topCandidates(1).first else { continue }
                                        let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                                        guard !text.isEmpty else { continue }
                                        let b = o.boundingBox
                                        let topLeftRect = CGRect(
                                            x: b.origin.x,
                                            y: 1.0 - (b.origin.y + b.size.height),
                                            width: b.size.width,
                                            height: b.size.height
                                        )
                                        pass2Elements.append(RecognizedTextElement(
                                            text: text,
                                            normalizedRect: topLeftRect,
                                            confidence: candidate.confidence
                                        ))
                                    }
                                }
                                req2.recognitionLevel = .accurate
                                req2.usesLanguageCorrection = true
                                req2.automaticallyDetectsLanguage = true
                                req2.recognitionLanguages = langs
                                try? VNImageRequestHandler(cgImage: enhancedCG, options: [:]).perform([req2])
                                
                                for item2 in pass2Elements {
                                    let overlaps = elements.contains { item1 in
                                        let inter = item1.normalizedRect.intersection(item2.normalizedRect)
                                        guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
                                        let area1 = item1.normalizedRect.width * item1.normalizedRect.height
                                        let area2 = item2.normalizedRect.width * item2.normalizedRect.height
                                        let union = area1 + area2 - (inter.width * inter.height)
                                        return union > 0 ? (inter.width * inter.height) / union > 0.35 : false
                                    }
                                    if !overlaps {
                                        elements.append(item2)
                                    }
                                }
                            }
                        }
                    }
                    
                    // Deduplicate overlapping observations
                    var deduped: [RecognizedTextElement] = []
                    for el in elements {
                        let isDupe = deduped.contains { existing in
                            let inter = existing.normalizedRect.intersection(el.normalizedRect)
                            guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
                            let interArea = inter.width * inter.height
                            let elArea = el.normalizedRect.width * el.normalizedRect.height
                            let existArea = existing.normalizedRect.width * existing.normalizedRect.height
                            let overlapRatio = interArea / min(elArea, existArea)
                            if overlapRatio > 0.70 && (existing.text == el.text || existing.text.contains(el.text) || el.text.contains(existing.text)) {
                                return true
                            }
                            return false
                        }
                        if !isDupe {
                            deduped.append(el)
                        }
                    }
                    resumeOnce(deduped)
                }

                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                request.recognitionLanguages = langs

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    resumeOnce([])
                }
            }
        }
    }
}
