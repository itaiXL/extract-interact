import SwiftUI

struct ReaderCommands: Commands {
    @FocusedValue(\.reader) private var reader

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Extract & Interact", systemImage: "info.circle") {
                reader?.showingAbout = true
            }
            .disabled(reader?.ready != true)
        }
        CommandGroup(replacing: .newItem) {
            Button("Open PDF…", systemImage: "folder") { reader?.importing = true }
                .keyboardShortcut("o")
                .disabled(reader?.ready != true)
            SampleMenu(reader: reader)
                .disabled(reader?.ready != true)
        }
        CommandMenu("Extract") {
            Button(reader?.discovering == true ? "Hide Discover" : "Show Discover",
                   systemImage: "photo.on.rectangle.angled") { reader?.discovering.toggle() }
                .keyboardShortcut("f", modifiers: [])
                .disabled(reader?.canExtract != true)
            Divider()
            Button("Select Area", systemImage: "viewfinder") { reader?.selecting = true }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(reader?.canExtract != true)
            Button("Extract Page…", systemImage: "doc") { reader?.extractPage() }
                .keyboardShortcut("e")
                .disabled(reader?.canExtract != true)
            Button("Cancel Selection") { reader?.selecting = false }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(reader?.selecting != true)
        }
        CommandMenu("Go") {
            Button("Previous Page", systemImage: "chevron.up") { reader?.step(-1) }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(reader?.canStep(-1) != true)
            Button("Next Page", systemImage: "chevron.down") { reader?.step(1) }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(reader?.canStep(1) != true)
            Divider()
            Button("Fit Width", systemImage: "arrow.left.and.right") { reader?.fitWidth() }
                .keyboardShortcut("0")
                .disabled(reader?.canRead != true)
        }
    }
}

private struct ReaderKey: FocusedValueKey {
    typealias Value = Reader
}

extension FocusedValues {
    var reader: Reader? {
        get { self[ReaderKey.self] }
        set { self[ReaderKey.self] = newValue }
    }
}

struct SampleMenu: View {
    let reader: Reader?

    var body: some View {
        Menu("Open Sample", systemImage: "book") {
            Button("Volcano", systemImage: "mountain.2") { reader?.openSample() }
            Button("Figures", systemImage: "chart.xyaxis.line") { reader?.openSample("Figures") }
            Button("Night Sky", systemImage: "moon.stars") { reader?.openSample("Night Sky") }
        }
    }
}
