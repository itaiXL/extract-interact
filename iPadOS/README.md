# Extract & Interact for iPad

Development preview 0.2 (3) · iPadOS 17 or later · iPad only

Open [ExtractInteract.xcworkspace](../ExtractInteract.xcworkspace) in Xcode. Choose the **ExtractInteractPad** scheme and an iPad simulator or your connected iPad. For a physical device, choose a development team for this target. Keep local overrides such as `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` in the ignored `iPadOS/Signing.local.xcconfig` file. Xcode can contact Apple for device provisioning.

## Try the reader

1. Choose **Folder → Open Sample → Volcano**. With Discover on, touch and hold the outlined volcano until it lifts. Drag it into a note. The separate text labels should stay behind.
2. Use **Select Area** to include the labels. Save the result to **On My iPad**. Try [Figures](../docs/Figures.pdf) for a chart and photo, or [Night Sky](../docs/Night%20Sky.pdf) for eight separate moons.
3. Open **Folder → About → License**. The full [combined license](../LICENSE) is available offline. Return to the reader and check that your page is unchanged.

Discover scans visible pages. Scans, cropped or rotated content and vector figures may include surrounding marks. Use **Select Area** when a figure has no box. The preview reads PDFs up to 100 MB and exports PNG or a flattened image-only PDF, capped at 8 megapixels and 4096 pixels per edge.

## Source

[App](App) contains the native SwiftUI interface, PDFKit viewer, menus and exports. [Core](Core) handles discovery, PDF input and rendering. Both app targets compile [Shared](../Shared) directly. The iPad target bundles the three practice PDFs from [docs](../docs) and the root license. The [tests](Tests) run separately on macOS.

## Core checks

Run these commands from the repository root on a Mac with Xcode. They write only test outputs to a fresh directory under the ignored build folder.

```sh
(
  set -e
  mkdir -p .build
  output=$(mktemp -d "$PWD/.build/ipad-checks.XXXXXX")
  cd iPadOS
  xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -module-cache-path "$output/Modules" ../Shared/*.swift Core/*.swift Tests/*.swift \
    -o "$output/CoreChecks"
  "$output/CoreChecks" "$output"
)
```

The checks exercise synthetic PDFs, drag payloads and exported pixels. Test touch gestures and menus separately on an iPad.
