# Contributing to Extract & Interact

Start with the [two-page sample](docs/Figures.pdf). In a report, include your macOS or iPadOS version, build configuration, steps, expected result and actual result. Use synthetic material you are free to share. Leave private PDFs, credentials and personal document details out of reports and commits.

## Before you contribute

Review the [Apache License 2.0 with Commons Clause v1.0](LICENSE) before submitting code. Submit only work you have the right to contribute. Unless explicitly stated otherwise, contributions submitted for inclusion are covered by the project’s combined terms. Keep attribution and license notices intact and mark modified files.

For public issues or pull requests, use a GitHub no-reply address if you want to keep your email private. Never attach a private PDF, local file paths or signing credentials.

## Working in Xcode

Open [ExtractInteract.xcworkspace](ExtractInteract.xcworkspace). Both apps compile the Swift files in [Shared](Shared). For a change there, build both schemes and run the [iPad core checks](iPadOS/README.md#core-checks) alongside the relevant Mac tests. Keep platform-specific code in [macOS](macOS) or [iPadOS](iPadOS).

### Mac tests

Use the ExtractInteract scheme on My Mac. The app and test targets use synchronized folders. Keep the app sandbox enabled. Do not commit personal team IDs, provisioning profiles or per-user scheme state.

Open the Test navigator in Xcode. Try **RegressionCopyTests** with the default Debug configuration first. For your change, run the affected tests and check a nearby behavior that should stay unchanged.

| Area | Tests |
| --- | --- |
| Figure clicks and snips | RegressionCopyTests, RegressionVectorTests |
| Multi-part pictures | RegressionBandTests, RegressionEdgeTests |
| Search and cancellation | RegressionFindTests, IntegrationSearchTests |
| Signing and local data | SandboxAndIsolationTests, RegressionPrivacyTests |
| Author privacy and repeated saves | PDFAnnotationEngineTests, RandomizedSaveTests |
| Opening a two-page PDF | IntegrationSignedTests |

The signed viewer test loads `ViewerPages.pdf` from the test bundle. Keep it out of the app target. Debug and tests use a private pasteboard. Never switch automated tests to the system clipboard.

Some integration tests create temporary documents, exercise versioning or open AppKit windows. Run those in an isolated test environment with disposable data. Visual scenarios expect a background viewer with private pasteboard and offscreen capture. The full suite was developed with an isolated host and can behave differently in an ordinary Xcode session. A skipped or unexecuted test is not a pass.

## Changes

Keep each change focused. Include a reproducible test where possible. For a save change, reopen the result and check what happens to unrelated marks. For a copy change, inspect the receiving formats and pixels. Include any failures or remaining limits in your description.
