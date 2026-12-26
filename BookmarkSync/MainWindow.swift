import AppKit
import SwiftUI
import SyncCore

enum Page: Hashable { case overview, settings, record(UUID) }

final class Navigator: ObservableObject {
    @Published var page: Page? = .overview
}

/// The app's window: the current state, past syncs and settings.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    private let sync: SyncController
    private let updates: Updates
    private let navigator = Navigator()
    private var window: NSWindow?

    init(sync: SyncController, updates: Updates) { self.sync = sync; self.updates = updates }

    var isInFront: Bool { NSApp.isActive && window?.isKeyWindow == true }

    /// Opens the window, at `page` if given.
    func show(_ page: Page? = nil) {
        if let page { navigator.page = page }
        let window = self.window ?? make()
        self.window = window
        // While the window is open the app is in the Dock and ⌘-Tab, so it can't get lost behind others.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Puts the cursor in the search field. SwiftUI's `isPresented` does so only the first time.
    func search() {
        show()
        func field(in view: NSView?) -> NSSearchField? { view as? NSSearchField ?? view?.subviews.lazy.compactMap { field(in: $0) }.first }
        // A window that was just made has no field until it is laid out.
        DispatchQueue.main.async { [window] in _ = field(in: window?.contentView?.superview).map { window?.makeFirstResponder($0) } }
    }

    /// Lets go of the window: the app runs for weeks, and closed views would still redraw with every sync.
    func windowWillClose(_ notification: Notification) {
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }

    private func make() -> NSWindow {
        let host = NSHostingController(rootView: MainView(sync: sync, history: sync.history, updates: updates, navigator: navigator))
        host.sceneBridgingOptions = [.toolbars, .title]
        host.sizingOptions = [.minSize]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.toolbarStyle = .unified
        w.title = "Bookmark Sync"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: 1000, height: 740))
        w.center()
        w.setFrameAutosaveName("Main")
        return w
    }
}

private struct MainView: View {
    @ObservedObject var sync: SyncController
    @ObservedObject var history: HistoryStore
    let updates: Updates
    @ObservedObject var navigator: Navigator
    @State private var search = ""

    var body: some View {
        NavigationSplitView {
            Sidebar(look: StatusLook(sync), records: found, searching: !query.isEmpty, page: $navigator.page)
                .searchable(text: $search, placement: .sidebar, prompt: "Search History")
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            detail.toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(sync.paused ? "Resume Syncing" : "Pause Syncing", systemImage: sync.paused ? "play.fill" : "pause.fill") { sync.paused.toggle() }
                        .help(sync.paused ? "Resume syncing" : "Pause syncing")
                    Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { sync.syncNow() }
                        .help("Sync now")
                        .keyboardShortcut("r")
                        .disabled(!sync.canSyncNow)
                }
            }
        }
        .frame(minWidth: 800, minHeight: 480)
    }

    @ViewBuilder private var detail: some View {
        switch navigator.page {
        case .settings:
            SettingsView(sync: sync, history: history, updates: updates)
        case .record(let id):
            if let record = history.records.first(where: { $0.id == id }) {
                DiffView(record: record, filter: query, sync: sync).id(record.id)
            } else {
                ContentUnavailableView("Not in the History", systemImage: "clock.arrow.circlepath", description: Text("Only the latest \(HistoryStore.limit) syncs are kept."))
                    .navigationTitle("History")
            }
        case .overview, nil:
            OverviewView(sync: sync, history: history) { navigator.page = $0 }
        }
    }

    private var query: String { search.trimmingCharacters(in: .whitespaces) }
    private var found: [SyncRecord] {
        query.isEmpty ? history.records : history.records.filter { $0.rows.contains { $0.matches(query) } }
    }
}

private struct Sidebar: View {
    let look: StatusLook
    let records: [SyncRecord]
    let searching: Bool
    @Binding var page: Page?

    var body: some View {
        List(selection: $page) {
            Section {
                HStack {
                    Label("Overview", systemImage: "rectangle.grid.1x2")
                    if look.action != nil {
                        Spacer()
                        Image(systemName: "exclamationmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .orange).accessibilityLabel("Needs attention")
                    }
                }
                .tag(Page.overview)
                Label("Settings", systemImage: "gearshape").tag(Page.settings)
            }
            Section("History") {
                if records.isEmpty {
                    Text(searching ? "No Matches" : "No Changes Yet").foregroundStyle(.secondary)
                }
                ForEach(records) { RecordRow(record: $0).tag(Page.record($0.id)) }
            }
        }
    }
}
