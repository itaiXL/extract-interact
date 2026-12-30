import XCTest
import Security
import PDFKit
@testable import ExtractInteract

@MainActor
final class SandboxAndIsolationTests: XCTestCase {

    private var folder: URL!

    override func setUp() async throws {
        folder = try PDFFixture.makeTemporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func entitlementValue(_ key: String) -> Any? {
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        return SecTaskCopyValueForEntitlement(task, key as CFString, nil)
    }

    func testExactAppSandboxEntitlementsAreSignedAndNoDisallowedEntitlementsExist() throws {
        let requiredTrue = [
            "com.apple.security.app-sandbox",
            "com.apple.security.files.user-selected.read-write",
            "com.apple.security.print",
            "com.apple.security.files.bookmarks.app-scope"
        ]
        for key in requiredTrue {
            let value = entitlementValue(key) as? Bool
            XCTAssertEqual(value, true, "Expected entitlement \(key) to be true")
        }

        let disallowed = [
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.network.client",
            "com.apple.security.network.server",
            "com.apple.security.device.audio-input",
            "com.apple.security.automation.apple-events",
            "com.apple.security.temporary-exception.apple-events",
            "com.apple.security.files.all",
            "com.apple.security.files.user-selected.read-only"
        ]
        for key in disallowed {
            let value = entitlementValue(key)
            XCTAssertNil(value, "Disallowed entitlement \(key) must not be present")
        }
    }

    func testPrivacyManifestIsBundledAndDeclaresZeroTrackingAndZeroDataCollected() throws {
        let privacyURL = try XCTUnwrap(
            Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "PrivacyInfo.xcprivacy must be copied into app bundle resources"
        )
        let data = try Data(contentsOf: privacyURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )

        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(plist["NSPrivacyTrackingDomains"] as? [String], [])
        let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        XCTAssertTrue(collected.isEmpty)

        let apiTypes = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let categoryNames = Set(apiTypes.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })
        XCTAssertTrue(categoryNames.contains("NSPrivacyAccessedAPICategoryUserDefaults"))
        XCTAssertTrue(categoryNames.contains("NSPrivacyAccessedAPICategoryFileTimestamp"))
    }

    func testBundleAndStorageIdentifiersAreSelfContained() throws {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "app.extractinteract.community")
        XCTAssertEqual(ViewerDocumentStateStore.attributeName, "app.extractinteract.viewer-state#S")
        XCTAssertTrue(NativePDFExtractor.defaultClipboardDirectory.path.hasSuffix("ExtractInteract/Clipboard"))
        let figScans = try XCTUnwrap(PDFBackgroundDocument.defaultCacheFolder)
        XCTAssertTrue(figScans.path.hasSuffix("ExtractInteract/FigureScans"))

        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["LSApplicationCategoryType"] as? String, "public.app-category.productivity")
        XCTAssertEqual(info["NSHumanReadableCopyright"] as? String, "Copyright © 2026 @itaiXL")

        let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        XCTAssertTrue(urlTypes.isEmpty, "App should not register custom URL schemes")

        let docTypes = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        let contentTypes = docTypes.flatMap { ($0["LSItemContentTypes"] as? [String]) ?? [] }
        XCTAssertEqual(contentTypes, ["com.adobe.pdf"])
    }

    func testSecurityScopedBookmarkStoreRoundTripsRecentPDF() throws {
        let defaultsKey = "ExtractInteract_RecentSecurityBookmarks"
        let previous = UserDefaults.standard.array(forKey: defaultsKey)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
        }

        let pdfURL = folder.appendingPathComponent("BookmarkRoundTrip.pdf")
        try PDFFixture.makeData(pages: [PDFFixture.Page(text: [.init("Hello", at: CGPoint(x: 40, y: 40))])]).write(to: pdfURL)

        SecurityScopedBookmarkStore.shared.saveBookmark(for: pdfURL)
        let resolved = SecurityScopedBookmarkStore.shared.resolvedRecentURLs()
        XCTAssertTrue(resolved.contains(pdfURL.standardizedFileURL))

        let accessed = SecurityScopedBookmarkStore.shared.beginAccessing(pdfURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: accessed.path))
        SecurityScopedBookmarkStore.shared.endAccessing(pdfURL)
    }
}
