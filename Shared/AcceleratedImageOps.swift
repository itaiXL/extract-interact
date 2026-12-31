import Foundation
import Accelerate
import CoreGraphics

/// Accelerate (`vImage` + `vDSP`) SIMD image processing helpers for Apple Silicon.
nonisolated public enum AcceleratedImageOps {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static var rgba8888Format: vImage_CGImageFormat {
        vImage_CGImageFormat(
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            colorSpace: Unmanaged.passUnretained(srgbSpace),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            version: 0,
            decode: nil,
            renderingIntent: .defaultIntent
        )
    }

    /// Resamples any `CGImage` into a tightly packed sRGB RGBA8888 buffer using `vImageScale_ARGB8888`.
    private static func makeRGBA8888Buffer(
        from cgImage: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        highQuality: Bool = true
    ) -> [UInt8]? {
        guard targetWidth > 0, targetHeight > 0 else { return nil }
        var dst = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)

        var format = rgba8888Format
        var srcBuf = vImage_Buffer()
        let initErr = vImageBuffer_InitWithCGImage(
            &srcBuf,
            &format,
            nil,
            cgImage,
            vImage_Flags(kvImageNoFlags)
        )
        if initErr == kvImageNoError, srcBuf.data != nil {
            defer { free(srcBuf.data) }
            let flags = vImage_Flags(highQuality ? kvImageHighQualityResampling : kvImageNoFlags)
            let scaleErr = dst.withUnsafeMutableBytes { rawPtr -> vImage_Error in
                var dstBuf = vImage_Buffer(
                    data: rawPtr.baseAddress,
                    height: vImagePixelCount(targetHeight),
                    width: vImagePixelCount(targetWidth),
                    rowBytes: targetWidth * 4
                )
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, flags)
            }
            if scaleErr == kvImageNoError {
                return dst
            }
        }

        // Fallback if source colorspace cannot be directly converted by vImageBuffer_InitWithCGImage.
        guard let ctx = CGContext(
            data: &dst,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: srgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = highQuality ? .high : .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return dst
    }

    /// Detects chromatic (non-grayscale) page regions in a 32×32 SIMD downsample (`vImage` + `vDSP`).
    public static func hasChromaticRegions(_ cgImage: CGImage) -> Bool {
        let w = 32
        let h = 32
        let count = w * h
        guard let rgba = makeRGBA8888Buffer(from: cgImage, targetWidth: w, targetHeight: h, highQuality: false) else {
            return true
        }

        var r = [Float](repeating: 0, count: count)
        var g = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        rgba.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_vfltu8(base, 4, &r, 1, vDSP_Length(count))
            vDSP_vfltu8(base.advanced(by: 1), 4, &g, 1, vDSP_Length(count))
            vDSP_vfltu8(base.advanced(by: 2), 4, &b, 1, vDSP_Length(count))
        }

        let rgMax = vDSP.maximum(r, g)
        let maxRGB = vDSP.maximum(rgMax, b)
        let rgMin = vDSP.minimum(r, g)
        let minRGB = vDSP.minimum(rgMin, b)
        let delta = vDSP.subtract(maxRGB, minRGB)

        var chromatic = 0
        for d in delta where d > 28.0 {
            chromatic += 1
        }
        return chromatic * 25 >= count
    }

    /// Computes color bucket count, max channel standard deviation, and alpha variability via `vImage` + `vDSP`.
    public static func channelStdDevAndAlphaStats(
        _ cgImage: CGImage
    ) -> (buckets: Int, stdDev: Double, hasVariableAlpha: Bool)? {
        let dim = 24
        guard var rgba = makeRGBA8888Buffer(from: cgImage, targetWidth: dim, targetHeight: dim, highQuality: false) else {
            return nil
        }

        // Convert premultiplied RGBA8888 -> straight alpha RGBA8888 in-place before reading RGB channels.
        let unpreErr = rgba.withUnsafeMutableBytes { rawPtr -> vImage_Error in
            var buf = vImage_Buffer(
                data: rawPtr.baseAddress,
                height: vImagePixelCount(dim),
                width: vImagePixelCount(dim),
                rowBytes: dim * 4
            )
            return vImageUnpremultiplyData_RGBA8888(&buf, &buf, vImage_Flags(kvImageNoFlags))
        }
        let usedStraightAlpha = (unpreErr == kvImageNoError)

        var rVals: [Double] = []
        var gVals: [Double] = []
        var bVals: [Double] = []
        let pixelCount = dim * dim
        rVals.reserveCapacity(pixelCount)
        gVals.reserveCapacity(pixelCount)
        bVals.reserveCapacity(pixelCount)

        var minA = 255
        var maxA = 0
        var buckets = Set<Int>()

        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Int(rgba[i + 3])
            minA = min(minA, a)
            maxA = max(maxA, a)
            guard a > 12 else { continue }
            let r: Double
            let g: Double
            let b: Double
            if usedStraightAlpha {
                r = min(1.0, Double(rgba[i]) / 255.0)
                g = min(1.0, Double(rgba[i + 1]) / 255.0)
                b = min(1.0, Double(rgba[i + 2]) / 255.0)
            } else {
                let af = Double(a) / 255.0
                r = min(1.0, (Double(rgba[i]) / 255.0) / af)
                g = min(1.0, (Double(rgba[i + 1]) / 255.0) / af)
                b = min(1.0, (Double(rgba[i + 2]) / 255.0) / af)
            }
            rVals.append(r)
            gVals.append(g)
            bVals.append(b)
            buckets.insert((Int(r * 15) << 8) | (Int(g * 15) << 4) | Int(b * 15))
        }

        let hasVariableAlpha = (maxA - minA) > 38
        guard !rVals.isEmpty else {
            return (0, 0, hasVariableAlpha)
        }

        func popStdDev(_ vals: [Double]) -> Double {
            guard !vals.isEmpty else { return 0 }
            let mean = vDSP.mean(vals)
            let centered = vDSP.add(-mean, vals)
            let ss = vDSP.sumOfSquares(centered)
            return sqrt(ss / Double(vals.count))
        }

        let maxStd = max(popStdDev(rVals), max(popStdDev(gVals), popStdDev(bVals)))
        return (buckets.count, maxStd, hasVariableAlpha)
    }

    /// Resizes a `CGImage` into an sRGB RGBA8888 `CGImage` using `vImageScale_ARGB8888`.
    public static func scaleRGBA8888(_ cgImage: CGImage, to size: CGSize) -> CGImage? {
        let targetW = max(1, Int(size.width.rounded()))
        let targetH = max(1, Int(size.height.rounded()))
        guard let rgba = makeRGBA8888Buffer(from: cgImage, targetWidth: targetW, targetHeight: targetH, highQuality: true) else {
            return nil
        }
        let cfData = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: targetW * 4,
            space: srgbSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Removes a contiguous outer background (sampled from corners or pure white) via border-seeded
    /// 4-connected flood-fill with 1 px edge feathering, leaving interior highlights intact.
    public static func removeWhiteOrEdgeBackground(
        from cgImage: CGImage,
        tolerance: UInt8 = 26
    ) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        let pixelCount = w * h
        guard w > 0, h > 0,
              var rgba = makeRGBA8888Buffer(from: cgImage, targetWidth: w, targetHeight: h, highQuality: false) else {
            return nil
        }

        _ = rgba.withUnsafeMutableBytes { rawPtr -> vImage_Error in
            var buf = vImage_Buffer(
                data: rawPtr.baseAddress,
                height: vImagePixelCount(h),
                width: vImagePixelCount(w),
                rowBytes: w * 4
            )
            return vImageUnpremultiplyData_RGBA8888(&buf, &buf, vImage_Flags(kvImageNoFlags))
        }

        let tol = Int(tolerance)
        let cornerIndices = [0, w - 1, (h - 1) * w, (h - 1) * w + (w - 1)]
        var opaqueCorners: [(r: Int, g: Int, b: Int)] = []
        for cIdx in cornerIndices {
            let o = cIdx * 4
            if rgba[o + 3] > 200 {
                opaqueCorners.append((Int(rgba[o]), Int(rgba[o + 1]), Int(rgba[o + 2])))
            }
        }

        var bgR = 255
        var bgG = 255
        var bgB = 255
        if let first = opaqueCorners.first {
            let cornersAgree = opaqueCorners.allSatisfy {
                max(abs($0.r - first.r), max(abs($0.g - first.g), abs($0.b - first.b))) <= tol
            }
            let allNearWhite = opaqueCorners.allSatisfy { $0.r >= 235 && $0.g >= 235 && $0.b >= 235 }
            if cornersAgree || allNearWhite {
                bgR = opaqueCorners.map(\.r).reduce(0, +) / opaqueCorners.count
                bgG = opaqueCorners.map(\.g).reduce(0, +) / opaqueCorners.count
                bgB = opaqueCorners.map(\.b).reduce(0, +) / opaqueCorners.count
            }
        }

        @inline(__always)
        func isSeedOrFillable(_ pIdx: Int) -> Bool {
            let o = pIdx * 4
            let a = rgba[o + 3]
            if a == 0 { return true }
            let dr = abs(Int(rgba[o]) - bgR)
            let dg = abs(Int(rgba[o + 1]) - bgG)
            let db = abs(Int(rgba[o + 2]) - bgB)
            return max(dr, max(dg, db)) <= tol
        }

        var visited = [Bool](repeating: false, count: pixelCount)
        var queue: [Int] = []
        queue.reserveCapacity(w * 2 + h * 2)

        func enqueueIfMatch(_ pIdx: Int) {
            guard !visited[pIdx], isSeedOrFillable(pIdx) else { return }
            visited[pIdx] = true
            queue.append(pIdx)
        }

        for x in 0..<w {
            enqueueIfMatch(x)
            if h > 1 { enqueueIfMatch((h - 1) * w + x) }
        }
        if h > 2 {
            for y in 1..<(h - 1) {
                enqueueIfMatch(y * w)
                if w > 1 { enqueueIfMatch(y * w + (w - 1)) }
            }
        }

        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let x = p % w
            let y = p / w
            if x > 0 { enqueueIfMatch(p - 1) }
            if x + 1 < w { enqueueIfMatch(p + 1) }
            if y > 0 { enqueueIfMatch(p - w) }
            if y + 1 < h { enqueueIfMatch(p + w) }
        }

        for p in queue {
            let o = p * 4
            rgba[o] = 0
            rgba[o + 1] = 0
            rgba[o + 2] = 0
            rgba[o + 3] = 0
        }

        // 1-pixel anti-aliased edge feathering along newly exposed silhouette boundary
        let outerTol = tol * 2
        if tol > 0 {
            for y in 0..<h {
                let rowStart = y * w
                for x in 0..<w {
                    let p = rowStart + x
                    if visited[p] { continue }
                    let o = p * 4
                    let a = rgba[o + 3]
                    guard a > 0 else { continue }
                    let touchesBg =
                        (x > 0 && visited[p - 1]) ||
                        (x + 1 < w && visited[p + 1]) ||
                        (y > 0 && visited[p - w]) ||
                        (y + 1 < h && visited[p + w])
                    guard touchesBg else { continue }
                    let dist = max(abs(Int(rgba[o]) - bgR), max(abs(Int(rgba[o + 1]) - bgG), abs(Int(rgba[o + 2]) - bgB)))
                    if dist <= outerTol {
                        let scale = max(0.15, min(1.0, Double(dist - tol) / Double(tol)))
                        rgba[o + 3] = UInt8((Double(a) * scale).rounded())
                    }
                }
            }
        }

        _ = rgba.withUnsafeMutableBytes { rawPtr -> vImage_Error in
            var buf = vImage_Buffer(
                data: rawPtr.baseAddress,
                height: vImagePixelCount(h),
                width: vImagePixelCount(w),
                rowBytes: w * 4
            )
            return vImagePremultiplyData_RGBA8888(&buf, &buf, vImage_Flags(kvImageNoFlags))
        }

        let cfData = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: srgbSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
