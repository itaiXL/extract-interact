import AppKit
@preconcurrency import PDFKit

nonisolated public extension Notification.Name {
    static let PDFPageThumbnailDidInvalidate = Notification.Name("ExtractInteract.PDFPageThumbnailDidInvalidate")
}

/// Image cache only. Rendering belongs to the viewer’s private thumbnail lane,
/// or to the main actor for an unsaved edit. Keys belong to one open document.
nonisolated public final class SlideThumbnailCache: @unchecked Sendable {
    public static let shared = SlideThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()

    @MainActor private static let sessions = NSMapTable<PDFDocument, NSString>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: [.strongMemory]
    )

    // Protected thumbnails live only in the presenting cell. Keep a unique
    // invalidation key so a late draw still cannot enter the shared cache.
    private static let protectedPrefix = "private-"

    @MainActor static func key(for document: PDFDocument) -> String {
        if let key = sessions.object(forKey: document) { return key as String }
        let key = (document.isEncrypted ? protectedPrefix : "") + UUID().uuidString
        sessions.setObject(key as NSString, forKey: document)
        return key
    }

    private init() {
        let profile = HardwareProfile.current
        cache.countLimit = profile.thumbnailCacheCountLimit
        cache.totalCostLimit = profile.thumbnailCacheByteLimit
    }

    public func get(for docKey: String, pageIndex: Int) -> NSImage? {
        guard !docKey.hasPrefix(Self.protectedPrefix) else { return nil }
        let key = "retina_v3_\(docKey)_\(pageIndex)" as NSString
        return cache.object(forKey: key)
    }

    public func set(_ image: NSImage, for docKey: String, pageIndex: Int) {
        guard !docKey.hasPrefix(Self.protectedPrefix) else { return }
        let key = "retina_v3_\(docKey)_\(pageIndex)" as NSString
        let cost = Int(image.size.width * image.size.height * 4)
        cache.setObject(image, forKey: key, cost: cost)
    }

    public func invalidate(docKey: String, pageIndex: Int) {
        let key = "retina_v3_\(docKey)_\(pageIndex)" as NSString
        cache.removeObject(forKey: key)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .PDFPageThumbnailDidInvalidate,
                object: nil,
                userInfo: ["docKey": docKey, "pageIndex": pageIndex]
            )
        }
    }

    func releaseIdleResources() {
        cache.removeAllObjects()
    }

    public func clear() {
        releaseIdleResources()
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .PDFPageThumbnailDidInvalidate,
                object: nil,
                userInfo: ["docKey": "", "pageIndex": -1]
            )
        }
    }
}
