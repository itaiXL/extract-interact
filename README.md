# Extract & Interact

**Copy a figure from a PDF on your Mac in one click.** Need the arrows and labels too? Press **S** and drag around the part of the page you want.

[Download for Mac · 1.1 preview (.dmg)](https://github.com/itaiXL/extract-interact/releases/download/v1.1.0-rc.1/Extract-Interact-1.1-universal.dmg) · [Build from source](#build-from-source) · [Release notes](CHANGELOG.md) · [Report a bug](https://github.com/itaiXL/extract-interact/issues/new?template=bug-report.md)

macOS 14 or later · Apple silicon and Intel · Swift and PDFKit · [itaiXL](https://github.com/itaiXL)

## One slide, two ways to copy

| Click the picture | Press **S** and drag |
| --- | --- |
| ![A sunset over blue hills, without the slide’s annotation](docs/assets/figure.png) | ![The same sunset with the slide’s red line and label](docs/assets/area.png) |
| Paste the original picture into your notes. | Keep the marks that explain it. |

Open the [practice PDF](docs/Figures.pdf) and go to **page 2**. In reading mode, press **F** to show detected figures. Click the picture and paste it into your notes. Then focus the page, press **S** and drag around the picture and its label. Paste again to compare.

The red line and label on this slide are separate PDF objects. If a label is already part of the picture, both copies keep it. For a flattened scan, use **S** to select just the region you need.

## Install on a Mac

1. Download **Extract-Interact-1.1-universal.dmg** from [Releases](https://github.com/itaiXL/extract-interact/releases/tag/v1.1.0-rc.1). The ZIP and TAR archives contain the source code.
2. Open the disk image and drag **Extract & Interact** to **Applications**.
3. Wait for the copy to finish, eject the disk and open the app from Applications.

> Apple hasn’t notarized this locally signed preview. If macOS blocks it, keep your security settings enabled. You can build it yourself in Xcode or wait for a notarized release.

The disk image includes an illustrated guide and the license. To check the download, compare its SHA-256 digest with [SHA256SUMS.txt](https://github.com/itaiXL/extract-interact/releases/download/v1.1.0-rc.1/SHA256SUMS.txt).

## Working with a PDF

- Search text, recognize scanned pages with Vision and jump between sections.
- Highlight passages, leave sticky notes and add text boxes.
- Try copying the chart on page 1 of the practice PDF. Supported line art can be copied as a vector PDF. The receiving app chooses which available format to paste.

Each copy replaces the contents of your Mac clipboard. A full embedded image can include pixels outside the visible crop. Inspect the result before sharing it. Use a spare copy for edits and reopen it to check the result. See [privacy and local storage](PRIVACY.md) and [known limitations](CHANGELOG.md#known-limitations).

## Build from source

The 1.1 preview was built with Xcode 27.3. The app targets macOS 14 and later.

1. Clone this repository or download and unzip the source archive from [Releases](https://github.com/itaiXL/extract-interact/releases/tag/v1.1.0-rc.1).
2. Open [ExtractInteract.xcodeproj](ExtractInteract.xcodeproj) in Xcode. Select the **ExtractInteract** scheme and **My Mac**.
3. Choose **Product → Build**. The project uses local signing and has no external package dependencies.

**For pasting into another app**, use a Release build. In Xcode, choose **Product → Scheme → Edit Scheme → Run → Info**, set **Build Configuration** to **Release**, then choose **Product → Run**. The default Debug configuration uses a private clipboard for testing.

## Explore the code

| Start with | What it does |
| --- | --- |
| [NativePDFExtractor.swift](ExtractInteract/Services/NativePDFExtractor.swift) | Finds pictures and prepares clipboard formats |
| [FigureVectorExport.swift](ExtractInteract/Services/FigureVectorExport.swift) | Exports supported figures as vector artwork |
| [PDFAnnotationEngine.swift](ExtractInteract/Services/PDFAnnotationEngine.swift) | Creates and edits annotations |
| [PDFDocumentSaver.swift](ExtractInteract/Services/PDFDocumentSaver.swift) | Writes changes to disk |
| [RegressionCopyTests.swift](ExtractInteractTests/RegressionCopyTests.swift) | Checks what a copy includes and what it leaves out |

[Browse issues](https://github.com/itaiXL/extract-interact/issues), [report a bug](https://github.com/itaiXL/extract-interact/issues/new?template=bug-report.md) or [contribute a change](CONTRIBUTING.md). Reports are public. Please use the practice PDF or a made-up example and leave out private documents and identifying screenshots.

## License

The [Apache License 2.0 and Commons Clause v1.0](LICENSE) apply together to the source code and the Mac app. You can read, build, modify and share the code under these terms. When sharing copies, include the combined license and all required notices.

The Commons Clause restricts selling the app, including a renamed copy, and charging for products or services whose value comes entirely or substantially from the app’s functionality. It allows some commercial uses, such as using the app at work.

© 2026 itaiXL
