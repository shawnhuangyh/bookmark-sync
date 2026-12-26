import AppKit
import SwiftUI
import SyncCore

// MARK: - One sync in a list

/// What a sync did, when, and how much it changed in each browser.
struct RecordRow: View {
    let record: SyncRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record.headline).lineLimit(1).help(record.headline)
            HStack(spacing: 10) {
                Text(Self.when(record.date)).foregroundStyle(.secondary)
                ForEach(Side.allCases, id: \.self) { side in
                    let counts = record.counts(on: side)
                    if counts.values.contains(where: { $0 > 0 }) {
                        HStack(spacing: 4) {
                            Image(nsImage: Browser.icon(side)).resizable().frame(width: 12, height: 12).accessibilityLabel(side.name)
                            ChangeCounts(counts: counts, side: side)
                        }
                    }
                }
                if record.failures > 0 {
                    Label("\(record.failures.formatted()) failed", systemImage: "exclamationmark.triangle.fill").labelStyle(.titleAndIcon).foregroundStyle(.orange)
                }
            }
            .font(.system(size: 11))
            .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    /// "16:12", "Yesterday 09:30", "17 Dec 10:02"
    static func when(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday \(time)" }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))) \(time)"
    }
}

/// "+2 ~1 →1 −1", coloured like a code editor's change markers, or "2 added  1 edited" in words.
struct ChangeCounts: View {
    let counts: [Op.Verb: Int]
    let side: Side
    var inWords = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let parts = Tone.changes.compactMap { t in t.verb.map { (t, counts[$0] ?? 0) } }.filter { $0.1 > 0 }
        if parts.isEmpty {
            Text("No changes").foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                ForEach(parts, id: \.0) { tone, n in
                    Text(inWords ? "\(n.formatted()) \(tone.word)" : "\(tone.marker)\(n.formatted())").monospacedDigit().fontWeight(.medium)
                        .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(tone.color))
                        .help("\(n.formatted()) \(tone.label) \(side.name)")
                }
            }
        }
    }
}

extension SyncRecord {
    func counts(on side: Side) -> [Op.Verb: Int] {
        Dictionary(uniqueKeysWithValues: Tone.changes.compactMap(\.verb).map { ($0, count($0, on: side)) })
    }
}

extension SyncRecord.Row {
    /// The browser the sync changed, or the first if it changed both.
    var changed: Side { Side.allCases.first { !sides[$0.rawValue].verbs.isEmpty } ?? .safari }
    /// The item as the sync left it, or as it was if it's gone. A refused one is only in the other browser.
    var item: SyncRecord.Item? {
        let change = sides[changed.rawValue]
        return change.after ?? change.before ?? sides[changed.other.rawValue].after
    }
    var title: String { item.flatMap { $0.title.isEmpty ? nil : $0.title } ?? "Untitled" }
    /// "Added to Safari", or for an undo "Deleted from Safari and Chrome"
    var sentence: String {
        let both = sides[0].verbs == sides[1].verbs && Tone(sides[0]) == Tone(sides[1])
        return Tone.sentence(sides[changed.rawValue], changed) + (both ? " and \(changed.other.name)" : "")
    }

    func matches(_ text: String) -> Bool {
        // The same item usually shows up on both sides, before and after: look at each version once.
        var seen: [SyncRecord.Item] = []
        for case let item? in sides.flatMap({ [$0.before, $0.after] }) where !seen.contains(item) {
            if item.title.localizedStandardContains(text) || item.url?.localizedStandardContains(text) == true { return true }
            seen.append(item)
        }
        return false
    }
}

// MARK: - The diff

/// One sync as a diff with Safari and Chrome side by side, like a side-by-side diff in a code editor.
struct DiffView: View {
    let record: SyncRecord
    /// Shows only the rows that match, if not empty.
    let filter: String
    @ObservedObject var sync: SyncController
    /// What can still be taken back.
    @State private var undo: Undo.Outcome?

    private struct FolderGroup: Identifiable {
        let id: String
        let folder: String
        var rows: [SyncRecord.Row]
    }

    var body: some View {
        let groups = self.groups
        Group {
            if groups.isEmpty {
                ContentUnavailableView.search(text: filter).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(groups) { group in
                            FolderHeader(paths: record.folders[group.folder] ?? [[], []])
                            ForEach(group.rows) { row in
                                DiffRow(row: row, undo: undo?.rows.contains(row.id) == true && sync.canSyncNow ? { takeBack(row) } : nil)
                                Divider().opacity(0.6)
                            }
                        }
                    }
                    .padding(.top, 10)
                }
            }
        }
        .topBar {
            Columns { side in ColumnHeader(record: record, side: side) }
                .glass(in: Capsule())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .navigationTitle(record.headline)
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Undo Sync…", systemImage: "arrow.uturn.backward", action: takeBackAll)
                    .help(undo?.rows.isEmpty == false ? "Take back what this sync did, in both browsers" : "Nothing in this sync can be taken back")
                    .disabled(undo?.rows.isEmpty != false || !sync.canSyncNow)
            }
        }
        .task(id: Moment(record: record.id, sync: sync.lastSync)) {
            let found = await sync.outcome(of: Undo(record))
            if !Task.isCancelled { undo = found }
        }
    }

    /// When to look again at what can be taken back.
    private struct Moment: Equatable { let record: UUID, sync: Date? }

    private func takeBackAll() {
        Task {
            guard let all = await sync.outcome(of: Undo(record)), !all.rows.isEmpty else { return }
            let other = all.rows.count - all.deleted - all.restored, left = record.rows.count - all.rows.count
            let text = [
                all.deleted > 0 ? "\(Self.bookmarks(all.deleted)) that it added will be deleted." : nil,
                all.restored > 0 ? "\(Self.bookmarks(all.restored)) that it deleted will be put back." : nil,
                other > 0 ? "\(other.formatted()) \(other == 1 ? "other change" : "other changes") will be taken back." : nil,
                left > 0 ? "\(left.formatted()) \(left == 1 ? "change stays, as it was" : "changes stay, as they were") changed again since, or can't be taken back." : nil,
                "This happens in both browsers. They are backed up first.",
            ].compactMap { $0 }.joined(separator: " ")
            confirm("Undo this sync?", text, "Undo Sync", deletes: all.deleted > 0) { sync.undo(Undo(record)) }
        }
    }

    private func takeBack(_ row: SyncRecord.Row) {
        Task {
            let one = Undo(record, rows: [row.id])
            guard let out = await sync.outcome(of: one), !out.rows.isEmpty else { return }
            guard out.deleted > 0 else { return sync.undo(one) } // Easy to take back in turn.
            confirm("Delete \(out.deleted == 1 && row.kind == .bookmark ? "“\(row.title)”" : Self.bookmarks(out.deleted)) from both browsers?",
                    "This takes back that \(out.deleted == 1 ? "it was" : "they were") added. Both browsers are backed up first.", "Delete", deletes: true) { sync.undo(one) }
        }
    }

    private static func bookmarks(_ n: Int) -> String { n == 1 ? "1 bookmark" : "\(n.formatted()) bookmarks" }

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
        var out: [FolderGroup] = []
        for row in record.rows where filter.isEmpty || row.matches(filter) {
            if out.last?.folder == row.folder { out[out.count - 1].rows.append(row) } else { out.append(FolderGroup(id: "\(out.count) \(row.folder)", folder: row.folder, rows: [row])) }
        }
        return out
    }
}

/// One changed item in both browsers, with a way back.
private struct DiffRow: View {
    let row: SyncRecord.Row
    /// `nil` if it can't be taken back.
    let undo: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        Columns { side in DiffCell(change: row.sides[side.rawValue], kind: row.kind, side: side) }
            .overlay(alignment: .trailing) {
                if hovering, let undo {
                    Button(name, systemImage: "arrow.uturn.backward", action: undo)
                        .help(help)
                        .controlSize(.small)
                        .background(.background, in: Capsule())
                        .padding(.trailing, 10)
                }
            }
            .onHover { hovering = $0 }
            .contextMenu { if let undo { Button(name, action: undo) } }
            .accessibilityActions { if let undo { Button(name, action: undo) } }
    }

    private var tone: Tone { Tone(row.sides[row.changed.rawValue]) }
    private var name: String { tone == .deleted ? "Restore" : tone == .added ? "Undo…" : "Undo" }
    private var help: String {
        switch tone {
        case .deleted: "Put it back in both browsers"
        case .added: "Delete it from both browsers"
        case .moved: "Move it back in both browsers"
        default: "Change it back in both browsers"
        }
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
            ChangeCounts(counts: record.counts(on: side), side: side).font(.system(size: 12))
        }
        .padding(.horizontal, 16)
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
        .background(.quaternary.opacity(0.5))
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
                Label("\(Tone.failure(change.verbs)): \(e)", systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Tone.failed.color)
            }
        }
    }
}

/// What happened to one browser's side of a row.
enum Tone: Hashable {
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

    var symbol: String {
        switch self {
        case .added: "plus"
        case .edited: "pencil"
        case .moved: "arrow.right"
        case .deleted: "minus"
        case .failed: "exclamationmark"
        case .same, .absent: "equal"
        }
    }

    static func failure(_ verbs: [Op.Verb]) -> String {
        if verbs.contains(.create) { return "Couldn't add" }
        if verbs.contains(.delete) { return "Couldn't delete" }
        if verbs.contains(.update) { return "Couldn't change" }
        return "Couldn't move"
    }

    /// "Added to Safari", "Reordered in Chrome", "Couldn't add to Chrome"
    static func sentence(_ change: SyncRecord.Change, _ side: Side) -> String {
        let tone = Tone(change), place = change.verbs.contains(.create) ? "to" : change.verbs.contains(.delete) ? "from" : "in"
        let done = tone == .failed ? failure(change.verbs) : tone == .moved && change.movedFrom == nil ? "Reordered" : tone.word.capitalized
        return "\(done) \(place) \(side.name)"
    }

    var word: String {
        switch self {
        case .added: "added"
        case .edited: "edited"
        case .moved: "moved"
        default: "deleted"
        }
    }

    /// "added to", "deleted from", …
    var label: String { "\(word) \(self == .added ? "to" : self == .deleted ? "from" : "in")" }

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
