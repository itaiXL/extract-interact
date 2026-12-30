# Release notes

## 1.1 preview · Build 2

[Download for Mac](https://github.com/itaiXL/extract-interact/releases/download/v1.1.0-rc.1/Extract-Interact-1.1-universal.dmg) · [Release assets](https://github.com/itaiXL/extract-interact/releases/tag/v1.1.0-rc.1) · [Report a bug](https://github.com/itaiXL/extract-interact/issues/new?template=bug-report.md)

This is the first public preview for Apple silicon and Intel Macs running macOS 14 or later.

### What you can try

- Click a detected picture to copy it, or press **S** and drag to include surrounding labels.
- Search a PDF and recognize text on scanned pages.
- Add highlights, sticky notes and text boxes. New marks leave the author field blank. Existing PDF metadata may still contain names.

### Known limitations

- The preview is locally signed and Apple hasn’t notarized it. If macOS blocks it, [build from source](README.md#build-from-source) or wait for a notarized release. Keep your Mac’s security settings enabled.
- Flattened pages may behave as a single image. Use the region tool when figures cannot be separated.
- In testing, changing transparency once cleared a figure selection, and a large PDF once took longer than expected to release memory after closing. Both cases passed on repeat. The causes remain open.

[Installation instructions](README.md#install-on-a-mac) · [Privacy](PRIVACY.md) · [License](LICENSE)
