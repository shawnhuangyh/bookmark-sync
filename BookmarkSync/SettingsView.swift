import SwiftUI
import SyncCore

struct SettingsView: View {
    @ObservedObject var sync: SyncController
    @ObservedObject var history: HistoryStore
    @ObservedObject var updates: Updates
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

    /// With the build number, which is all that tells one beta from the next.
    private static let version: String = {
        func info(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "" }
        return "\(info("CFBundleShortVersionString")) (\(info("CFBundleVersion")))"
    }()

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
            Section("Syncing") {
                Picker(selection: $sync.quiet) {
                    Text("Right Away").tag(0)
                    ForEach([10, 30, 60, 120, 300], id: \.self) { Text("After \(StatusLook.time($0))").tag($0) }
                } label: {
                    Text("Sync Edits in Chrome")
                    Text("Waits until there have been no edits for this long, so they sync together and Safari opens less often to upload them to iCloud. If the edits don't stop, they sync after 10 minutes.")
                }
            }
            Section("Updates") {
                Toggle(isOn: $updates.automatic) {
                    Text("Update Automatically")
                    Text("Updates are downloaded in the background and installed when the app quits.")
                }
                Toggle(isOn: $updates.beta) {
                    Text("Receive Beta Updates")
                    Text("Betas have the latest changes before they are released. If you turn this off, you keep this version until there is a newer release.")
                }
                LabeledContent {
                    Button(updates.waiting == nil ? "Check Now" : "Update…") { updates.check() }
                } label: {
                    Text("Version \(Self.version)")
                    if let waiting = updates.waiting { Text("Version \(waiting) is ready.") }
                }
            }
            .disabled(!updates.isAvailable)
            Section("Chrome Extension") {
                LabeledContent("Status") { Text(sync.chromeConnected ? "Connected" : "Not connected") }
                LabeledContent {
                    Button("Show in Finder") { sync.revealExtension() }
                } label: {
                    Text("Extension Folder")
                    Text("To install it, open chrome://extensions in Chrome, turn on Developer mode and drag the folder in. Leave Developer mode on, or Chrome turns the extension off when it is updated.").textSelection(.enabled)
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
