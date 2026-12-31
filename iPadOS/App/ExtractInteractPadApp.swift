import SwiftUI

@main
struct ExtractInteractPadApp: App {
    var body: some Scene {
        WindowGroup {
            ReaderView()
        }
        .commands {
            ReaderCommands()
        }
    }
}
