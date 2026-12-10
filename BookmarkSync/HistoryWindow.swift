import AppKit
import SwiftUI
import SyncCore

/// The Sync History window: past syncs on the left, the selected one on the right as a diff with
/// Safari and Chrome side by side, like a side-by-side diff in a code editor.
@MainActor
final class HistoryWindow: NSObject, NSWindowDelegate {
    private let history: HistoryStore
    private let selection = HistorySelection()
    private var window: NSWindow?

    init(history: HistoryStore) { self.history = history }

    /// Opens the window, showing `record` if given.
    func show(_ record: UUID? = nil) {
        if let record { selection.id = record }
        let window = self.window ?? make()
        self.window = window
        // While the window is open the app is in the Dock and ⌘-Tab, so it can't get lost behind others.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }

    private func make() -> NSWindow {
        let host = NSHostingController(rootView: HistoryView(history: history, selection: selection))
        host.sceneBridgingOptions = [.toolbars, .title]
        host.sizingOptions = [.minSize]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.toolbarStyle = .unified
        w.title = "Sync History"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: 1040, height: 660))
        w.center()
        w.setFrameAutosaveName("SyncHistory")
        return w
    }
}

final class HistorySelection: ObservableObject {
    @Published var id: UUID?
}

// MARK: - Window content

struct HistoryView: View {
    @ObservedObject var history: HistoryStore
    @ObservedObject var selection: HistorySelection
    @State private var filter = ""

    var body: some View {
        NavigationSplitView {
            HistorySidebar(records: history.records, selection: $selection.id)
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 340)
        } detail: {
            if let record = history.records.first(where: { $0.id == selection.id }) {
                DiffView(record: record, filter: filter)
            } else if history.records.isEmpty {
                ContentUnavailableView("No Changes Yet", systemImage: "arrow.left.arrow.right", description: Text("Each sync that changes a bookmark shows up here."))
            } else {
                ContentUnavailableView("No Sync Selected", systemImage: "arrow.left.arrow.right", description: Text("Choose a sync to see what it changed."))
            }
        }
        .searchable(text: $filter, placement: .toolbar, prompt: "Filter by title or URL")
        .navigationTitle("Sync History")
        .frame(minWidth: 760, minHeight: 420)
        .onAppear(perform: selectNewest)
        .onChange(of: history.records.first?.id) { selectNewest() }
    }

    private func selectNewest() {
        if selection.id == nil || !history.records.contains(where: { $0.id == selection.id }) { selection.id = history.records.first?.id }
    }
}

private struct HistorySidebar: View {
    let records: [SyncRecord]
    @Binding var selection: UUID?

    var body: some View {
        List(selection: $selection) {
            ForEach(days, id: \.day) { group in
                Section(Self.title(group.day)) {
                    ForEach(group.records) { RecordRow(record: $0) }
                }
            }
        }
    }

    /// Records are newest first, so each day's records are next to each other.
    private var days: [(day: Date, records: [SyncRecord])] {
        var out: [(day: Date, records: [SyncRecord])] = []
        for r in records {
            let day = Calendar.current.startOfDay(for: r.date)
            if out.last?.day == day { out[out.count - 1].records.append(r) } else { out.append((day, [r])) }
        }
        return out
    }

    private static func title(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct RecordRow: View {
    let record: SyncRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(record.date, format: .dateTime.hour().minute()).font(.system(size: 13, weight: .semibold))
                if record.firstSync != nil {
                    Text("First Sync").font(.system(size: 10, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                }
                Spacer(minLength: 0)
                if record.failures > 0 {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help("\(record.failures) changes couldn't be made")
                }
            }
            ForEach(Side.allCases, id: \.self) { side in
                HStack(spacing: 6) {
                    Text(side.name).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
                    ChangeCounts(record: record, side: side)
                }
                .font(.system(size: 11))
            }
        }
        .padding(.vertical, 3)
    }
}

/// "+2 ~1 →1 −1", coloured like a code editor's change markers.
private struct ChangeCounts: View {
    let record: SyncRecord
    let side: Side
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let parts = Tone.changes.compactMap { t in t.verb.map { (t, record.count($0, on: side)) } }.filter { $0.1 > 0 }
        if parts.isEmpty {
            Text("No changes").foregroundStyle(.tertiary)
        } else {
            HStack(spacing: 7) {
                ForEach(parts, id: \.0) { tone, n in
                    Text("\(tone.marker)\(n)").monospacedDigit().fontWeight(.medium)
                        .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(tone.color))
                        .help("\(n) \(tone.label) \(side.name)")
                }
            }
        }
    }
}

// MARK: - The diff

private struct DiffView: View {
    let record: SyncRecord
    let filter: String

    private struct FolderGroup: Identifiable {
        let id: String
        let folder: String
        var rows: [SyncRecord.Row]
    }

    var body: some View {
        let groups = self.groups
        VStack(spacing: 0) {
            Columns { side in ColumnHeader(record: record, side: side) }
            Divider()
            if groups.isEmpty {
                ContentUnavailableView.search(text: filter).frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.rows) { row in
                                    Columns { side in DiffCell(change: row.sides[side.rawValue], kind: row.kind, side: side) }
                                    Divider().opacity(0.6)
                                }
                            } header: {
                                FolderHeader(paths: record.folders[group.folder] ?? [[], []])
                            }
                        }
                    }
                }
                .id(record.id)
            }
        }
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        let when = record.date.formatted(date: .complete, time: .shortened)
        let mode: String? = switch record.firstSync {
        case .merge: "First sync: Merge Both"
        case .keepSafari: "First sync: Chrome made to match Safari"
        case .keepChrome: "First sync: Safari made to match Chrome"
        case nil: nil
        }
        return [when, mode].compactMap { $0 }.joined(separator: " · ")
    }

    /// Rows come grouped by folder; filtering keeps the grouping.
    private var groups: [FolderGroup] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        var out: [FolderGroup] = []
        for row in record.rows where f.isEmpty || Self.matches(row, f) {
            if out.last?.folder == row.folder { out[out.count - 1].rows.append(row) } else { out.append(FolderGroup(id: "\(out.count) \(row.folder)", folder: row.folder, rows: [row])) }
        }
        return out
    }

    private static func matches(_ row: SyncRecord.Row, _ f: String) -> Bool {
        row.sides.contains { c in [c.before, c.after].contains { item in item.map { $0.title.localizedCaseInsensitiveContains(f) || $0.url?.localizedCaseInsensitiveContains(f) == true } ?? false } }
    }
}

/// Safari on the left, Chrome on the right, split by a line. Every row uses it, so the columns line up.
private struct Columns<Cell: View>: View {
    @ViewBuilder let cell: (Side) -> Cell

    var body: some View {
        HStack(spacing: 0) {
            cell(.safari).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Rectangle().fill(.separator).frame(width: 1)
            cell(.chrome).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ColumnHeader: View {
    let record: SyncRecord
    let side: Side

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: Browser.icon(side)).resizable().frame(width: 20, height: 20)
            Text(side.name).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 8)
            ChangeCounts(record: record, side: side).font(.system(size: 12))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct FolderHeader: View {
    let paths: [[String]]

    var body: some View {
        Columns { side in
            Label(Browser.path(paths[side.rawValue], side), systemImage: "folder")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
        }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// One browser's half of a row.
private struct DiffCell: View {
    let change: SyncRecord.Change
    let kind: Kind
    let side: Side

    var body: some View {
        let tone = Tone(change)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(tone.marker)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(tone.color)
                .frame(width: 10)
            details(tone)
        }
        .padding(.vertical, 6)
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if tone == .absent { Hatch() } else if tone != .same { tone.color.opacity(0.09) }
        }
        .overlay(alignment: .leading) {
            if tone != .same && tone != .absent { tone.color.frame(width: 3) }
        }
        .help(tone.help(side))
    }

    @ViewBuilder private func details(_ tone: Tone) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let item = change.after ?? change.before {
                let old = change.before, edited = tone == .edited || change.verbs.contains(.update)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: kind == .folder ? "folder" : "bookmark").font(.system(size: 11)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        if edited, let old, let new = change.after, old.title != new.title {
                            let (a, b) = InlineDiff.pair(old.title, new.title)
                            Text(a).strikethrough(color: .red.opacity(0.5)).foregroundStyle(.secondary)
                            Text(b)
                        } else {
                            Text(item.title.isEmpty ? "Untitled" : item.title).strikethrough(tone == .deleted, color: .red.opacity(0.6))
                        }
                        if kind == .bookmark {
                            Group {
                                if edited, let old, let new = change.after, old.url != new.url {
                                    let (a, b) = InlineDiff.pair(old.url ?? "", new.url ?? "")
                                    Text(a).strikethrough(color: .red.opacity(0.5))
                                    Text(b)
                                } else if let url = item.url {
                                    Text(url)
                                }
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                }
            }
            if let from = change.movedFrom {
                Label("Moved from \(Browser.path(from, side))", systemImage: "arrow.turn.down.right").font(.system(size: 11)).foregroundStyle(Tone.moved.color)
            } else if change.verbs.contains(.move), change.error == nil {
                Label("Reordered", systemImage: "arrow.up.arrow.down").font(.system(size: 11)).foregroundStyle(Tone.moved.color)
            }
            if let e = change.error {
                Label("\(Self.failure(change.verbs)): \(e)", systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Tone.failed.color)
            }
        }
    }
}

extension DiffCell {
    static func failure(_ verbs: [Op.Verb]) -> String {
        if verbs.contains(.create) { return "Couldn't add" }
        if verbs.contains(.delete) { return "Couldn't delete" }
        if verbs.contains(.update) { return "Couldn't change" }
        return "Couldn't move"
    }
}

/// What happened to one browser's side of a row.
private enum Tone: Hashable {
    case added, edited, moved, deleted, failed
    /// Nothing done here: the change came from this browser.
    case same
    /// This browser doesn't have the item, before or after.
    case absent

    static let changes: [Tone] = [.added, .edited, .moved, .deleted]

    init(_ c: SyncRecord.Change) {
        if c.error != nil { self = .failed }
        else if c.verbs.contains(.create) { self = .added }
        else if c.verbs.contains(.delete) { self = .deleted }
        else if c.verbs.contains(.update) { self = .edited }
        else if c.verbs.contains(.move) { self = .moved }
        else { self = c.before == nil && c.after == nil ? .absent : .same }
    }

    var verb: Op.Verb? {
        switch self {
        case .added: .create
        case .edited: .update
        case .moved: .move
        case .deleted: .delete
        default: nil
        }
    }

    var color: Color {
        switch self {
        case .added: .green
        case .edited: .blue
        case .moved: .purple
        case .deleted: .red
        case .failed: .orange
        case .same, .absent: .secondary
        }
    }

    var marker: String {
        switch self {
        case .added: "+"
        case .edited: "~"
        case .moved: "→"
        case .deleted: "−"
        case .failed: "!"
        case .same, .absent: ""
        }
    }

    var label: String {
        switch self {
        case .added: "added to"
        case .edited: "edited in"
        case .moved: "moved in"
        default: "deleted from"
        }
    }

    func help(_ side: Side) -> String {
        switch self {
        case .added: "Added to \(side.name) by this sync"
        case .edited: "Changed in \(side.name) by this sync"
        case .moved: "Moved in \(side.name) by this sync"
        case .deleted: "Deleted from \(side.name) by this sync"
        case .failed: "This sync couldn't change \(side.name)"
        case .same: "Left as it was in \(side.name)"
        case .absent: "Not in \(side.name)"
        }
    }
}

/// Highlights the part that changed: whatever lies between the common start and the common end.
private enum InlineDiff {
    static func pair(_ old: String, _ new: String) -> (AttributedString, AttributedString) {
        let a = Array(old), b = Array(new)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var end = 0
        while end < a.count - start, end < b.count - start, a[a.count - 1 - end] == b[b.count - 1 - end] { end += 1 }
        func mark(_ c: [Character], _ color: Color) -> AttributedString {
            var middle = AttributedString(String(c[start..<(c.count - end)]))
            middle.backgroundColor = color.opacity(0.28)
            return AttributedString(String(c[..<start])) + middle + AttributedString(String(c[(c.count - end)...]))
        }
        return (mark(a, .red), mark(b, .green))
    }
}

/// Diagonal stripes where a browser has nothing, as a diff editor fills the side that has no line.
private struct Hatch: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 7
            }
            context.stroke(path, with: .color(.secondary.opacity(0.22)), lineWidth: 1)
        }
    }
}

/// How each browser names and shows things.
enum Browser {
    private static let icons: [Side: NSImage] = Dictionary(uniqueKeysWithValues: Side.allCases.map { side in
        let id = side == .safari ? "com.apple.Safari" : "com.google.Chrome"
        let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
        return (side, icon ?? NSImage(systemSymbolName: side == .safari ? "safari" : "globe", accessibilityDescription: side.name)!)
    })

    static func icon(_ side: Side) -> NSImage { icons[side]! }

    static func rootName(_ root: String, _ side: Side) -> String {
        switch (root, side) {
        case (RootRef.bar, .safari): "Favorites"
        case (RootRef.bar, .chrome): "Bookmarks Bar"
        case (_, .safari): "Bookmarks"
        case (_, .chrome): "Other Bookmarks"
        }
    }

    /// "Favorites › Dev › Tools"
    static func path(_ path: [String], _ side: Side) -> String {
        guard let root = path.first else { return "" }
        return ([rootName(root, side)] + path.dropFirst()).joined(separator: " › ")
    }
}
