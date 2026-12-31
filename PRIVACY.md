# Privacy

## Mac

Extract & Interact processes PDFs locally. Its [app sandbox](macOS/ExtractInteract/ExtractInteract.entitlements) allows access to user-selected files, saved file bookmarks and printing. The app’s [privacy manifest](macOS/ExtractInteract/PrivacyInfo.xcprivacy) declares no tracking or collected data.

- The app can store recent document bookmarks, viewer state, local backups, cached text and figure information. It can attach reading position to a file. Your storage service may sync files or metadata.
- New highlights, sticky notes and text boxes leave the author field blank. Existing annotations and PDF properties can still identify people.
- Copying and dragging may create temporary files. Other apps may read your Mac clipboard, and your settings may allow it to sync across devices.
- A full embedded image can extend beyond a visible crop. Check what you pasted. Use a dedicated redaction tool for sensitive information.
- Opening links in a PDF may pass a URL to another application. Printing and saving to a synced folder follow the destination’s settings.

## iPad

The reader opens a copy of your PDF in memory. Dragging a figure passes a PNG to the receiving app. An exported file goes to the location you choose in Files. For local storage, select **On My iPad**. Other destinations may sync files to a cloud service. The [iPad privacy manifest](iPadOS/App/Resources/PrivacyInfo.xcprivacy) declares no tracking or collected data.

## Public bug reports

Use the [practice PDF](docs/Figures.pdf) or a made-up example. Leave out personal documents, account information, passwords, identifying screenshots, full file paths and confidential text.
