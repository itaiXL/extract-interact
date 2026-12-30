import Foundation
import CoreImage
import CoreGraphics
import Metal

/// Adaptive hardware tuning profile scaled dynamically to the host Mac's Unified Memory and core count
/// (e.g., 8 GB Apple Silicon MacBook Air up through 64 GB 32-core-GPU M1 Max MacBook Pro).
nonisolated public struct HardwareProfile: Sendable {
    public let physicalMemoryGB: Int
    public let activeProcessorCount: Int
    public let hasMetalGPU: Bool
    public let thumbnailCacheCountLimit: Int
    public let thumbnailCacheByteLimit: Int
    public let thumbnailWorkerCount: Int
    public let ocrConcurrencyLimit: Int
    public let figureExportConcurrency: Int
    public let defaultRenderBudget: NativePDFExtractor.RenderBudget
    public let loupeMaxScale: CGFloat
    public let gpuLoupeEnabled: Bool
    public let prefetchRadius: Int

    public static func make(
        physicalMemoryBytes: UInt64,
        activeProcessorCount: Int,
        hasMetalGPU: Bool
    ) -> HardwareProfile {
        let memGB = max(1, Int((physicalMemoryBytes &+ (512 * 1024 * 1024)) / (1024 * 1024 * 1024)))
        let cores = max(1, activeProcessorCount)
        let thumbnailCacheCountLimit = memGB >= 48 ? 2400 : (memGB >= 16 ? 1200 : 600)
        let thumbnailCacheByteLimit = memGB >= 48 ? (512 * 1024 * 1024) : (memGB >= 16 ? (256 * 1024 * 1024) : (100 * 1024 * 1024))
        let thumbnailWorkerCount = cores >= 9 ? 6 : (cores >= 5 ? 4 : 2)
        let ocrConcurrencyLimit = memGB >= 48 ? 4 : (memGB >= 32 ? 3 : (memGB >= 16 ? 2 : 1))
        let figureExportConcurrency = max(2, min(max(2, cores - 2), 6))
        let defaultRenderBudget: NativePDFExtractor.RenderBudget = memGB >= 48
            ? NativePDFExtractor.RenderBudget(maxPixelEdge: 16_384, maxTotalPixels: 256_000_000)
            : (memGB >= 32
                ? NativePDFExtractor.RenderBudget(maxPixelEdge: 12_288, maxTotalPixels: 128_000_000)
                : .standard)
        let loupeMaxScale: CGFloat = memGB >= 32 ? 5.0 : 4.0
        let gpuLoupeEnabled = hasMetalGPU
        let prefetchRadius = memGB >= 32 ? 6 : (memGB >= 16 ? 4 : 2)

        return HardwareProfile(
            physicalMemoryGB: memGB,
            activeProcessorCount: cores,
            hasMetalGPU: hasMetalGPU,
            thumbnailCacheCountLimit: thumbnailCacheCountLimit,
            thumbnailCacheByteLimit: thumbnailCacheByteLimit,
            thumbnailWorkerCount: thumbnailWorkerCount,
            ocrConcurrencyLimit: ocrConcurrencyLimit,
            figureExportConcurrency: figureExportConcurrency,
            defaultRenderBudget: defaultRenderBudget,
            loupeMaxScale: loupeMaxScale,
            gpuLoupeEnabled: gpuLoupeEnabled,
            prefetchRadius: prefetchRadius
        )
    }

    public static let current: HardwareProfile = {
        let info = ProcessInfo.processInfo
        return make(
            physicalMemoryBytes: info.physicalMemory,
            activeProcessorCount: info.activeProcessorCount,
            hasMetalGPU: MTLCreateSystemDefaultDevice() != nil
        )
    }()

    /// Shared Metal-backed `CIContext` in sRGB for GPU-accelerated OCR color flattening and image ops.
    public static let sharedMetalCIContext: CIContext = {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: srgb,
            .outputColorSpace: srgb
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            options[.useSoftwareRenderer] = false
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()
}
