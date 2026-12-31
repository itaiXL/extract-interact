import SwiftUI

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "Version \(release) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 8) {
                        if let icon = UIImage(named: "AppIcon76x76") {
                            Image(uiImage: icon)
                                .resizable()
                                .frame(width: 76, height: 76)
                                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                                .accessibilityHidden(true)
                        }
                        Text("Extract & Interact")
                            .font(.title2.bold())
                        Text(version)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical)
                    .listRowBackground(Color.clear)
                }
                Section {
                    NavigationLink {
                        LicenseView()
                    } label: {
                        Label("License", systemImage: "doc.text")
                    }
                } footer: {
                    Text("Copyright 2026 itaiXL")
                }
            }
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct LicenseView: View {
    // The same file is distributed with the source and copied into the app by Xcode.
    private static let terms = Bundle.main.url(forResource: "LICENSE", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        Group {
            if let terms = Self.terms, !terms.isEmpty {
                ScrollView {
                    Text(verbatim: terms)
                        .font(.body)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: 660, alignment: .leading)
                        .padding(20)
                        .frame(maxWidth: .infinity)
                }
            } else {
                ContentUnavailableView("License Unavailable", systemImage: "doc.badge.ellipsis",
                                       description: Text("The bundled license could not be read."))
            }
        }
        .navigationTitle("License")
        .navigationBarTitleDisplayMode(.inline)
    }
}
