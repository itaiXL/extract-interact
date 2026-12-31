# Extract & Interact

**Copy a PDF figure in one click on your Mac.** Press **S** and drag to include the surrounding labels, arrows or captions.

**[Download for Mac · 1.1 preview (.dmg)](https://github.com/itaiXL/extract-interact/releases/download/v1.1.0-rc.1/Extract-Interact-1.1-universal.dmg)** · [Try the demo PDF](https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/Volcano.pdf) · [Installation](#install-on-a-mac) · [Build from source](#build-from-source)

Free for macOS 14 or later · Apple silicon and Intel · [Local PDF processing](PRIVACY.md)

> This preview is locally signed and hasn’t been notarized by Apple. If macOS blocks it, keep your security settings enabled. [Build with Xcode](#build-from-source) or wait for a notarized release.

<a href="https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/assets/demo-1.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/demo-1-poster.png">
    <img src="docs/assets/demo-1.gif" width="840" alt="Demo 1. Drag the volcano from a PDF into a study note, then press S, select the labeled diagram and paste it below as an answer key.">
  </picture>
</a>

**Download the 15-second videos** · [Demo 1 — Drag into notes (MP4)](https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/assets/demo-1.mp4) · [Original — Click to copy (MP4)](https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/assets/demo.mp4)

<details>
<summary>Watch the original demo · Click to copy or press S to include labels</summary>

<a href="https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/assets/demo.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/demo-poster.png">
    <img src="docs/assets/demo.gif" width="840" alt="Click the volcano to copy the illustration alone. Press S and drag to capture all four labels too.">
  </picture>
</a>

</details>

*Both demos use the app’s PDF viewer and original artwork. The pointer movements and paste results are illustrated. The study note is a mockup.*

## Make a study card from one diagram

Download [Volcano.pdf](https://github.com/itaiXL/extract-interact/raw/refs/heads/main/docs/Volcano.pdf). In Extract & Interact, choose **File → Open PDF…** and select the downloaded file. Open a blank note alongside it.

| Front · Test yourself | Back · Check the labels |
| --- | --- |
| ![A volcano in cross-section with no labels](docs/assets/volcano-figure.png) | ![The same volcano with its crater, lava flow, main vent and magma chamber labeled](docs/assets/volcano-area.png) |
| In reading mode, drag the figure into a note that accepts image drops. You can also click the figure and paste with **⌘V**. | Click the PDF page to focus it. Press **S**, drag around the diagram and its labels, then paste with **⌘V**. |

**No figure boxes?** Press **F** once to show them. If boxes are already visible, **F** hides them. Each new copy replaces the previous clipboard contents.

**Why do the labels disappear?** In this PDF, the text sits on top of the image. A click copies the underlying image. **S** copies the part of the page you see. Labels baked into an image stay in both copies.

## Install on a Mac

1. Download **Extract-Interact-1.1-universal.dmg** from [Releases](https://github.com/itaiXL/extract-interact/releases/tag/v1.1.0-rc.1). The ZIP and TAR archives contain the source code.
2. Open the disk image and drag **Extract & Interact** to **Applications**.
3. Wait for the copy to finish, eject the disk and open the app from Applications.

The disk image includes an illustrated guide and the license. To check the download, compare its SHA-256 digest with [SHA256SUMS.txt](https://github.com/itaiXL/extract-interact/releases/download/v1.1.0-rc.1/SHA256SUMS.txt). See the [release notes](CHANGELOG.md) for known limitations.

## More to try

- Right-click a figure and choose **Add Figure to Shelf**. Collect several, then copy them side by side, stacked or in a grid. **Save All** exports individual PNGs.
- Search text, recognize scanned pages with Vision and jump between sections.
- Highlight passages, leave sticky notes and add text boxes.
- Try copying the chart on page 1 of [Figures.pdf](docs/Figures.pdf). Supported line art can be copied as a vector PDF. The receiving app chooses which available format to paste.

A full embedded image can include pixels outside the visible crop. Inspect the result before sharing it. Use a spare copy for edits and reopen it to check the result. See [privacy and local storage](PRIVACY.md) and [known limitations](CHANGELOG.md#known-limitations).

## Build from source

Open [ExtractInteract.xcworkspace](ExtractInteract.xcworkspace) at the repository root. Both projects use the [shared Swift sources](Shared), so keep the folders together.

| Platform | Xcode scheme | Destination |
| --- | --- | --- |
| [macOS 14 or later](macOS) | **ExtractInteract** | My Mac |
| [iPadOS 17 or later](iPadOS/README.md) | **ExtractInteractPad** | iPad or iPad simulator |

**Mac.** Debug uses a private clipboard for testing. For manual cross-app paste, choose **Product → Scheme → Edit Scheme → Run → Info**, set **Build Configuration** to **Release** and choose **Product → Run**. The 1.1 preview was built with Xcode 27.3. Its source archive contains the original standalone Mac project.

**iPad.** This native preview is in development. See [iPad setup and sample exercises](iPadOS/README.md) for signing, Discover and drag-and-drop.

## Explore the code

| Start with | What it does |
| --- | --- |
| [Shared](Shared) | Figure geometry, image processing and app icon artwork for both platforms |
| [iPad reader](iPadOS/App/Reader) | SwiftUI menus, PDFKit pages and drag gestures |
| [iPad core](iPadOS/Core) | Figure discovery, image export and PDF reading |
| [NativePDFExtractor.swift](macOS/ExtractInteract/Services/NativePDFExtractor.swift) | Finds pictures and prepares clipboard formats |
| [FigureVectorExport.swift](macOS/ExtractInteract/Services/FigureVectorExport.swift) | Exports supported figures as vector artwork |
| [PDFAnnotationEngine.swift](macOS/ExtractInteract/Services/PDFAnnotationEngine.swift) | Creates and edits annotations |
| [PDFDocumentSaver.swift](macOS/ExtractInteract/Services/PDFDocumentSaver.swift) | Writes changes to disk |
| [RegressionCopyTests.swift](macOS/ExtractInteractTests/RegressionCopyTests.swift) | Checks what a copy includes and what it leaves out |

[Browse issues](https://github.com/itaiXL/extract-interact/issues), [report a bug](https://github.com/itaiXL/extract-interact/issues/new?template=bug-report.md) or [contribute a change](CONTRIBUTING.md). Reports are public. Please use the practice PDF or a made-up example and leave out private documents and identifying screenshots.

## License

The [Apache License 2.0 and Commons Clause v1.0](LICENSE) apply together to the source code and both the Mac and iPad apps. You can read, build, modify and share the code under these terms. When sharing copies, include the combined license and all required notices.

The Commons Clause restricts selling the app, including a renamed copy, and charging for products or services whose value comes entirely or substantially from the app’s functionality. It allows some commercial uses, such as using the app at work.

© 2026 itaiXL
