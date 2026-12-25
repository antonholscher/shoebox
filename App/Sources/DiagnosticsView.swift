import SwiftUI

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var log = ""
    @State private var driveResult: String?
    @State private var isTesting = false

    var body: some View {
        List {
            Section {
                Button(isTesting ? "Testing…" : "Test Drive Speed") {
                    guard let volume = model.drive?.backup.volume else { return }
                    isTesting = true
                    Task {
                        let result = await Task.detached { await Diagnostics.testDrive(volume) }.value
                        Diagnostics.log("drive test: " + result)
                        driveResult = result
                        isTesting = false
                        await reload()
                    }
                }
                .disabled(model.drive == nil || isTesting || model.isBusy)
                if let driveResult { Text(driveResult) }
                Button("Try Opening Recently Deleted") {
                    // Undocumented, so only an experiment here. The normal flow never relies on it.
                    guard let url = URL(string: "photos-navigation://album?name=recently-deleted") else { return }
                    openURL(url) { accepted in Diagnostics.log("recently-deleted link accepted=\(accepted)") }
                }
            } footer: { Text("The drive test writes a temporary 256 MB file and removes it again.") }

            Section {
                ShareLink("Share Log", item: log).disabled(log.isEmpty)
                Button("Clear Log", role: .destructive) { Diagnostics.clear(); log = "" }
            } footer: { Text("The log has counts, speeds and error codes. It has no photos, file names or places.") }

            Section("Log") {
                Text(log.isEmpty ? "Empty" : log).font(.caption2.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("Diagnostics")
        .task { await reload() }
    }

    private func reload() async { log = await Diagnostics.text() }
}
