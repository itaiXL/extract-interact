import AppKit

/// Native in-memory password prompt for locked PDFs. Never alters the file on disk.
enum PDFPasswordPrompt {
    @MainActor
    static func promptForPassword(filename: String, wrongPasswordEntered: Bool = false) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = wrongPasswordEntered
            ? "That password did not open “\(filename)”."
            : "“\(filename)” is password-protected."
        alert.informativeText = "Enter the password to open it. The file itself is not changed."

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Password"
        alert.accessoryView = field
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let entered = field.stringValue
        return entered.isEmpty ? nil : entered
    }
}
