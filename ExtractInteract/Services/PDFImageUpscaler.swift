//
//  PDFImageUpscaler.swift
//  ExtractInteract
//
//  Enlarges a figure without inventing detail, choosing by what the figure actually is.
//

import Accelerate
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import PDFKit

/// Enlarges an extracted figure.
///
/// The important decision is made before any filtering: **anything vector or text-bearing is
/// re-rendered from the PDF rather than interpolated.** Re-rendering is exact at any magnification,
/// so a diagram, chart or labelled figure comes out genuinely sharp instead of plausibly smooth.
/// Interpolation is reserved for true photographs, where there is no vector source to go back to.
///
/// Sharpening is **off by default** on purpose. Unsharp masking rings around hard edges, and the
/// hard black lines of a medical diagram are exactly where that ringing is most visible and most
/// misleading. It is available, subtly, for photographic figures that ask for it.
nonisolated public enum PDFImageUpscaler {

    /// What an upscale was actually produced from, so the result can be reported honestly.
    public enum Method: Sendable, Equatable {
        /// Re-rendered from the PDF at the requested size: exact, no interpolation at all.
        case vectorReRender
        /// Interpolated from the authentic embedded pixels.
        case lanczos(sharpened: Bool)
        /// Already at or above the requested size, so nothing was done.
        case unchanged
    }

    public struct Result: Sendable {
        public let image: NSImage
        public let method: Method
        /// Pixels per PDF point of the returned image.
        public let density: CGFloat
    }

    /// Optional, deliberately mild sharpening for photographic figures. The defaults are chosen to
    /// stay below visible ringing; raising them is what produces halos.
    public struct Sharpening: Sendable {
        public var radius: Double
        public var intensity: Double

        public init(radius: Double = 0.8, intensity: Double = 0.3) {
            self.radius = radius
            self.intensity = intensity
        }

        public static let subtle = Sharpening()
    }

    private static let sharedContext: CIContext = {
        CIContext(options: [
            .useSoftwareRenderer: false,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        ])
    }()

    /// A figure action uses the layer's own pixels, even when a label,
    /// arrow or different photo overlaps it. Keep its native aspect ratio.
    static func enlargeFigure(_ image: NSImage, scale: CGFloat, sharpening: Sharpening?) -> Result? {
        guard scale.isFinite, scale > 1, let cg = image.resolvedCGImage(),
              image.size.width > 0, image.size.height > 0 else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let budget = NativePDFExtractor.RenderBudget.current
        let factor = min(scale, budget.maxPixelEdge / max(w,h),
                         (budget.maxTotalPixels / (w*h)).squareRoot())
        let width = Int((w * factor).rounded(.down)), height = Int((h * factor).rounded(.down))
        guard width > cg.width, height > cg.height else {
            return Result(image: image, method: .unchanged, density: w / image.size.width)
        }
        guard let result = lanczos(cg, targetWidth: width, targetHeight: height, sharpening: sharpening) else {
            return nil
        }
        return Result(image: NSImage(cgImage: result, size: image.size),
                      method: .lanczos(sharpened: sharpening != nil),
                      density: CGFloat(width) / image.size.width)
    }

    /// Upscales the region `pdfRect` of `page` to `scale` times its current density.
    ///
    /// Pass `sharpening` only when the caller knows the figure is photographic; it is ignored for
    /// the vector path, which has no interpolation artefacts to compensate for.
    public static func upscale(
        region pdfRect: CGRect,
        on page: PDFPage,
        scale: CGFloat,
        sharpening: Sharpening? = nil
    ) -> Result? {
        guard scale > 1.0, pdfRect.width > 0.5, pdfRect.height > 0.5 else { return nil }

        let displaySize = pdfRect.applying(page.transform(for: .mediaBox)).standardized.size
        guard displaySize.width > 0.5, displaySize.height > 0.5 else { return nil }

        let extractor = NativePDFExtractor.shared
        let inkScan = extractor.scanPageInk(on: page)
        let rawIndex = page.document?.index(for: page) ?? NSNotFound
        let pageIndex = (rawIndex == NSNotFound) ? 0 : rawIndex

        // The authentic raster source, when the region provably is one embedded image.
        let authentic = extractor.authenticCrop(
            for: pdfRect,
            on: page,
            pageIndex: pageIndex,
            baseData: nil,
            inkScan: inkScan
        )

        if authentic == nil {
            // If the region is pure raster ink (zero vector primitives, zero visible text — e.g.
            // a semi-transparent /SMask photo, multi-slice raster, or rotated page raster), render
            // at native raster density and interpolate with Lanczos so we report `.lanczos` honestly
            // instead of claiming `.vectorReRender`.
            if extractor.isPureRasterRegion(
                pdfRect,
                on: page,
                pageIndex: pageIndex,
                baseData: nil,
                inkScan: inkScan
            ) {
                let baseScale = extractor.optimalRenderScale(
                    for: pdfRect,
                    on: page,
                    minimumScale: 1.0,
                    scannedImages: inkScan?.images
                )
                let baseRendered = extractor.renderRetinaCrop(page: page, cropRect: pdfRect, scale: baseScale)
                if let baseCG = baseRendered.resolvedCGImage() {
                    let currentDensity = CGFloat(baseCG.width) / max(1, displaySize.width)
                    let targetDensity = currentDensity * scale
                    let budget = NativePDFExtractor.RenderBudget.current
                    let ceiling = max(1, min(
                        budget.maxPixelEdge / max(displaySize.width, displaySize.height),
                        (budget.maxTotalPixels / max(1, displaySize.width * displaySize.height)).squareRoot()
                    ))
                    let finalDensity = min(targetDensity, ceiling)
                    let targetWidth = Int((displaySize.width * finalDensity).rounded())
                    let targetHeight = Int((displaySize.height * finalDensity).rounded())
                    if targetWidth > baseCG.width || targetHeight > baseCG.height,
                       let enlarged = lanczos(
                           baseCG,
                           targetWidth: targetWidth,
                           targetHeight: targetHeight,
                           sharpening: sharpening
                       ) {
                        return Result(
                            image: NSImage(cgImage: enlarged, size: displaySize),
                            method: .lanczos(sharpened: sharpening != nil),
                            density: finalDensity
                        )
                    }
                    return Result(image: baseRendered, method: .unchanged, density: currentDensity)
                }
            }

            // Vectors and/or visible text are present: re-render straight from the PDF display list.
            if let reRendered = reRender(
                region: pdfRect, on: page, scale: scale, scannedImages: inkScan?.images
            ) {
                return reRendered
            }
        }

        guard let source = authentic, let sourceCG = source.resolvedCGImage() else {
            // Last resort: still better to re-render the page region than to blow up a bitmap.
            return reRender(region: pdfRect, on: page, scale: scale, scannedImages: inkScan?.images)
        }

        let currentDensity = CGFloat(sourceCG.width) / max(1, displaySize.width)
        let targetDensity = currentDensity * scale
        let budget = NativePDFExtractor.RenderBudget.current
        let ceiling = max(1, min(
            budget.maxPixelEdge / max(displaySize.width, displaySize.height),
            (budget.maxTotalPixels / max(1, displaySize.width * displaySize.height)).squareRoot()
        ))
        let finalDensity = min(targetDensity, ceiling)

        let targetWidth = Int((displaySize.width * finalDensity).rounded())
        let targetHeight = Int((displaySize.height * finalDensity).rounded())
        guard targetWidth > sourceCG.width || targetHeight > sourceCG.height else {
            return Result(image: source, method: .unchanged, density: currentDensity)
        }

        guard let enlarged = lanczos(
            sourceCG,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            sharpening: sharpening
        ) else {
            return Result(image: source, method: .unchanged, density: currentDensity)
        }

        return Result(
            image: NSImage(cgImage: enlarged, size: displaySize),
            method: .lanczos(sharpened: sharpening != nil),
            density: finalDensity
        )
    }

    /// Re-renders the region straight from the PDF at the requested density. Exact at any size.
    private static func reRender(
        region pdfRect: CGRect,
        on page: PDFPage,
        scale: CGFloat,
        scannedImages: [PDFImageScanner.ExtractedImage]? = nil
    ) -> Result? {
        let extractor = NativePDFExtractor.shared
        let displaySize = pdfRect.applying(page.transform(for: .mediaBox)).standardized.size
        guard displaySize.width > 0.5, displaySize.height > 0.5 else { return nil }
        let baseScale = extractor.optimalRenderScale(
            for: pdfRect,
            on: page,
            minimumScale: 3.0,
            scannedImages: scannedImages
        )
        let budget = NativePDFExtractor.RenderBudget.current
        let ceiling = max(1, min(
            budget.maxPixelEdge / max(displaySize.width, displaySize.height),
            (budget.maxTotalPixels / max(1, displaySize.width * displaySize.height)).squareRoot()
        ))
        let density = min(baseScale * scale, ceiling)
        guard density > 0 else { return nil }

        let rendered = extractor.renderRetinaCrop(page: page, cropRect: pdfRect, scale: density)
        return Result(image: rendered, method: .vectorReRender, density: density)
    }

    /// Lanczos can overshoot independently in each channel. Associated
    /// integer color must stay within the resampled coverage, even at a
    /// sharp transition next to a fully transparent pixel.
    private static func constrainColor<T: FixedWidthInteger & UnsignedInteger>(
        _ type: T.Type, in context: CGContext, data: UnsafeMutableRawPointer
    ) {
        for y in 0..<context.height {
            let row = (data + y * context.bytesPerRow).assumingMemoryBound(to: T.self)
            for x in 0..<context.width {
                let p = row + 4*x
                let alpha = p[3]
                if alpha == T.max { continue }
                p[0] = min(p[0], alpha)
                p[1] = min(p[1], alpha)
                p[2] = min(p[2], alpha)
            }
        }
    }

    /// Keep the original profile and integer precision. Half-float output
    /// can store overshoot in the TIFF and lose opaque coverage at 4x.
    private static func scaleInteger(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let bits = image.bitsPerComponent
        guard let sourceSpace = image.colorSpace, !image.bitmapInfo.contains(.floatComponents),
              bits == 8 || bits == 16 else { return nil }
        let gray = sourceSpace.model == .monochrome && image.alphaInfo == .none
        let space: CGColorSpace
        if sourceSpace.model == .rgb || (gray && bits == 16) {
            space = sourceSpace
        } else if bits == 16 && (sourceSpace.model == .monochrome || sourceSpace.model == .cmyk) {
            // Direct replacement images can bypass the PDF decoder. Convert
            // these to the same export space while keeping 16-bit precision.
            space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        } else {
            return nil
        }
        let order: CGBitmapInfo = bits == 16 ? .byteOrder16Little : .byteOrder32Big
        let alpha: CGImageAlphaInfo = gray ? .none : .premultipliedLast
        guard let output = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits,
                                     bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue | order.rawValue),
              let bytes = output.data else { return nil }
        var format = vImage_CGImageFormat(
            bitsPerComponent: UInt32(bits), bitsPerPixel: UInt32(output.bitsPerPixel), colorSpace: Unmanaged.passUnretained(space),
            bitmapInfo: output.bitmapInfo, version: 0, decode: nil, renderingIntent: .defaultIntent)
        var source = vImage_Buffer()
        guard vImageBuffer_InitWithCGImage(&source, &format, nil, image, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            else { return nil }
        defer { free(source.data) }
        var target = vImage_Buffer(data: bytes, height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: output.bytesPerRow)
        let flags = vImage_Flags(kvImageHighQualityResampling)
        if gray {
            guard vImageScale_Planar16U(&source, &target, nil, flags) == kvImageNoError else { return nil }
        } else if bits == 16 {
            guard vImageScale_ARGB16U(&source, &target, nil, flags) == kvImageNoError else { return nil }
        } else {
            guard vImageScale_ARGB8888(&source, &target, nil, flags) == kvImageNoError else { return nil }
        }
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst: break
        default:
            if bits == 16 { constrainColor(UInt16.self, in: output, data: bytes) }
            else { constrainColor(UInt8.self, in: output, data: bytes) }
        }
        return output.makeImage()
    }

    /// Lanczos resample, optionally followed by a mild unsharp mask.
    static func lanczos(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        sharpening: Sharpening? = nil
    ) -> CGImage? {
        guard targetWidth > 0, targetHeight > 0,
              image.width > 0, image.height > 0,
              targetWidth <= 256_000_000 / targetHeight else { return nil }

        if let scaled = scaleInteger(image, width: targetWidth, height: targetHeight) {
            guard let sharpening, let space = scaled.colorSpace else { return scaled }
            let input = CIImage(cgImage: scaled)
            let filter = CIFilter.unsharpMask()
            filter.inputImage = input.clampedToExtent()
            filter.radius = Float(sharpening.radius)
            filter.intensity = Float(sharpening.intensity)
            guard let result = filter.outputImage else { return nil }
            let format: CIFormat = space.model == .monochrome ? .L16 : scaled.bitsPerComponent == 16 ? .RGBA16 : .RGBA8
            return sharedContext.createCGImage(result, from: input.extent, format: format, colorSpace: space)
        }

        // Clamp edge pixels outward before Lanczos resampling so filter support outside the bounds
        // never samples transparent black [0,0,0,0] and darkens the four edges.
        let input = CIImage(cgImage: image).clampedToExtent()
        let scaleY = CGFloat(targetHeight) / CGFloat(image.height)
        let aspect = (CGFloat(targetWidth) / CGFloat(image.width)) / scaleY

        let resampler = CIFilter.lanczosScaleTransform()
        resampler.inputImage = input
        resampler.scale = Float(scaleY)
        resampler.aspectRatio = Float(aspect)
        guard var output = resampler.outputImage else { return nil }

        if let sharpening {
            let sharpener = CIFilter.unsharpMask()
            sharpener.inputImage = output
            sharpener.radius = Float(sharpening.radius)
            sharpener.intensity = Float(sharpening.intensity)
            if let sharpened = sharpener.outputImage {
                output = sharpened
            }
        }

        // Crop back to the requested pixel extent and match CIFormat to the color space channel count
        // (calling .RGBA8 with a 1-channel DeviceGray space fails and returns nil).
        let target = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        let hasAlpha: Bool = {
            switch image.alphaInfo {
            case .none, .noneSkipLast, .noneSkipFirst: return false
            default: return true
            }
        }()
        let integer16 = image.bitsPerComponent == 16 && !image.bitmapInfo.contains(.floatComponents)
        if !hasAlpha, let cs = image.colorSpace, cs.model == .monochrome {
            let format: CIFormat = integer16 ? .L16 : image.bitsPerComponent > 8 ? .Lh : .L8
            if let grayOut = sharedContext.createCGImage(output, from: target, format: format, colorSpace: cs) {
                return grayOut
            }
        }
        let rgbSpace: CGColorSpace = {
            if let cs = image.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        let rgbFormat: CIFormat = integer16 ? .RGBA16 : image.bitsPerComponent > 8 ? .RGBAh : .RGBA8
        return sharedContext.createCGImage(output, from: target, format: rgbFormat, colorSpace: rgbSpace)
    }
}
