import SwiftUI
import SyncCore

struct SettingsView: View {
    @ObservedObject var sync: SyncController
    @ObservedObject var history: HistoryStore
    @State private var clearing = false

    var body: some View {
        GeometryReader { space in
            // Margins rather than a narrower form, so it still scrolls under the whole width of the toolbar.
            form.contentMargins(.horizontal, max(0, (space.size.width - 700) / 2), for: .scrollContent)
        }
        .background { Ambience().ignoresSafeArea() }
        .navigationTitle("Settings")
        .navigationSubtitle("")
        .confirmationDialog("Clear the sync history?", isPresented: $clearing) {
            Button("Clear History", role: .destructive) { history.clear() }
        } message: {
            Text("Your bookmarks and backups aren't affected.")
        }
    }

    private var form: some View {
        Form {
            Section("General") {
                Toggle(isOn: $sync.launchAtLogin) {
                    Text("Open at Login")
                    Text("Bookmarks sync only while Bookmark Sync and Chrome are open.")
                }
                if let error = sync.loginItemError {
                    Label("Couldn't change Open at Login: \(error)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Section("Chrome Extension") {
                LabeledContent("Status") { Text(sync.chromeConnected ? "Connected" : "Not connected") }
                LabeledContent {
                    Button("Show in Finder") { sync.revealExtension() }
                } label: {
                    Text("Extension Folder")
                    Text("To install it, open chrome://extensions in Chrome, turn on Developer mode and drag the folder in.").textSelection(.enabled)
                }
            }
            Section("Data") {
                LabeledContent {
                    Button("Show in Finder") { sync.openBackups() }
                } label: {
                    Text("Backups")
                    Text("Both browsers are backed up before every change. The first backup of each and the latest 50 are kept.")
                }
                LabeledContent {
                    Button("Clear…") { clearing = true }.disabled(history.records.isEmpty)
                } label: {
                    Text("History")
                    Text("The latest \(HistoryStore.limit) syncs are kept.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}
