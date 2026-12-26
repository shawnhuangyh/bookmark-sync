import AppKit
import SwiftUI
import SyncCore

/// The window's first page: how the two browsers stand, what needs a decision, and the latest syncs.
struct OverviewView: View {
    @ObservedObject var sync: SyncController
    @ObservedObject var history: HistoryStore
    let open: (Page) -> Void

    var body: some View {
        let look = StatusLook(sync)
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 6) {
                    Text(look.title).font(.system(size: 28, weight: .semibold))
                    if let detail = look.detail {
                        Text(detail).font(.title3).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    actions
                }
                .multilineTextAlignment(.center)
                Bridge(sync: sync, look: look)
                decision
                if sync.isSetUp, sync.copies != [0, 0] { Copies(counts: sync.copies) }
                if sync.isSetUp { RecentChanges(records: history.records, open: open) }
            }
            .frame(maxWidth: 660)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .background { Ambience().ignoresSafeArea() }
        .animation(.smooth, value: sync.status)
        .navigationTitle("Overview")
        .navigationSubtitle("")
    }

    /// For states with one obvious way out.
    @ViewBuilder private var actions: some View {
        Group {
            if SetupStep(sync) == nil {
                switch sync.status {
                case .paused: Button("Resume Syncing") { sync.paused = false }
                case .problem: Button("Try Again") { sync.syncNow() }
                case .needsAccess: Button("Open Full Disk Access Settings…") { sync.openAccessSettings() }
                case .waitingForChrome where !sync.extensionMissing: Button("Open Chrome") { sync.openChrome() }
                default: EmptyView()
                }
            }
        }
        .glassButton(prominent: true)
        .controlSize(.large)
        .padding(.top, 8)
    }

    /// For states that need more than a button.
    @ViewBuilder private var decision: some View {
        if let step = SetupStep(sync) {
            Panel { Setup(sync: sync, current: step) }
        } else if case .needsFirstSync(let previews) = sync.status {
            Panel { StartChoices(sync: sync, previews: previews).padding(16) }
        } else if case .needsApproval(let side, let missing) = sync.status {
            Panel { Missing(sync: sync, side: side, items: missing) }
        } else if sync.status == .waitingForChrome, sync.extensionMissing {
            Panel { Reconnect(sync: sync).padding(16) }
        }
    }
}

/// A pane of glass for a group of content.
private struct Panel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// Each browser's own colours behind its half of the page, for the glass to pick up.
struct Ambience: View {
    var body: some View {
        GeometryReader { space in
            ForEach(Side.allCases, id: \.self) { side in
                Image(nsImage: Browser.icon(side)).resizable().frame(width: 340, height: 340)
                    .blur(radius: 90)
                    .opacity(0.45)
                    .position(x: space.size.width * (side == .safari ? 0.24 : 0.76), y: 210)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The two browsers

/// Safari and Chrome, joined by the current state. A browser that syncs flows into the sign between
/// them; one that can't be reached comes apart from it.
private struct Bridge: View {
    @ObservedObject var sync: SyncController
    let look: StatusLook

    var body: some View {
        GlassGroup(spacing: 18) {
            HStack(spacing: 0) {
                BrowserCard(look: BrowserLook(.safari, sync))
                Spacer().frame(width: gap(sync.status != .needsAccess))
                sign.zIndex(1)
                Spacer().frame(width: gap(sync.chromeConnected))
                BrowserCard(look: BrowserLook(.chrome, sync))
            }
        }
    }

    private func gap(_ linked: Bool) -> CGFloat { linked && !sync.paused ? 4 : 26 }

    private var sign: some View {
        Group {
            // A view of its own, so the next sign doesn't start out at whatever angle this one had reached.
            if sync.status == .syncing {
                Image(systemName: look.sign).spins().transition(.blurReplace)
            } else {
                Image(systemName: look.sign).contentTransition(.symbolEffect(.replace)).symbolEffect(.bounce, value: sync.lastSync).transition(.blurReplace)
            }
        }
        .font(.system(size: 22, weight: .bold))
        .foregroundStyle(.white)
        .frame(width: 50, height: 50)
        .background(look.tint.gradient, in: Circle()) // Not a glass tint: that goes grey in an inactive window.
        .padding(8)
        .glass(in: Circle())
        .accessibilityLabel(look.title)
    }
}

private struct BrowserCard: View {
    let look: BrowserLook

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: Browser.icon(look.side)).resizable().frame(width: 56, height: 56)
            VStack(spacing: 2) {
                Text(look.side.name).font(.headline)
                Text(look.count.map { $0 == 1 ? "1 bookmark" : "\($0.formatted()) bookmarks" } ?? "–").monospacedDigit().contentTransition(.numericText())
            }
            // Not a `Label`: symbols of different heights would shift the two cards' text apart.
            HStack(spacing: 5) {
                Image(systemName: look.symbol).foregroundStyle(look.tint).frame(width: 18, height: 14)
                Text(look.note).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            }
            .font(.callout)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 160)
        .glass(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Decisions

private struct Setup: View {
    let sync: SyncController
    let current: SetupStep

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(SetupStep.allCases, id: \.self) { step in
                if step != .access { Divider().padding(.leading, 54).padding(.trailing, 16) }
                HStack(alignment: .top, spacing: 14) {
                    number(step)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(step.title).font(.headline).foregroundStyle(step.rawValue > current.rawValue ? .secondary : .primary).frame(minHeight: 24)
                        if step == current { details(step) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, step.rawValue < current.rawValue ? 9 : 14)
            }
        }
    }

    private func number(_ step: SetupStep) -> some View {
        Group {
            if step.rawValue < current.rawValue { Image(systemName: "checkmark").accessibilityLabel("Done") } else { Text("\(step.rawValue)") }
        }
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(step.rawValue > current.rawValue ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
        .frame(width: 24, height: 24)
        .background(step.rawValue < current.rawValue ? AnyShapeStyle(.green) : step == current ? AnyShapeStyle(.blue) : AnyShapeStyle(.quaternary), in: Circle())
    }

    @ViewBuilder private func details(_ step: SetupStep) -> some View {
        switch step {
        case .access:
            Text("In System Settings, turn on Bookmark Sync under Full Disk Access. Then reopen the app.").foregroundStyle(.secondary)
            Button("Open Full Disk Access Settings…") { sync.openAccessSettings() }.buttonStyle(.borderedProminent).controlSize(.large)
        case .chrome:
            Text("In Chrome, open chrome://extensions, turn on Developer mode, and drag in the extension folder.").foregroundStyle(.secondary).textSelection(.enabled)
            Button("Show Extension Folder") { sync.revealExtension() }.buttonStyle(.borderedProminent).controlSize(.large)
        case .start:
            if case .needsFirstSync(let previews) = sync.status { StartChoices(sync: sync, previews: previews) }
        }
    }
}

/// Chrome is open and its extension isn't there: what to check, the most likely first.
private struct Reconnect: View {
    let sync: SyncController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What to check in Chrome").font(.headline)
            step(1, "Open a window of the Chrome profile you sync. The extension works only while its profile is open.")
            step(2, "Open chrome://extensions. Turn on Developer mode and Bookmark Sync: without Developer mode, Chrome turns the extension off.")
            step(3, "If Bookmark Sync isn't in the list, drag in the extension folder.")
            Button("Show Extension Folder") { sync.revealExtension() }.padding(.leading, 26)
            step(4, "If it's on already, quit Chrome and open it again.")
            Text("It connects within a minute. What you change in Safari until then syncs afterwards.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n).").monospacedDigit().foregroundStyle(.secondary).frame(width: 16, alignment: .trailing)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Why one browser has more bookmarks than the other although they match.
private struct Copies: View {
    let counts: [Int]

    var body: some View {
        let sides = Side.allCases.filter { counts[$0.rawValue] > 0 }
        let places = sides.map { "\(counts[$0.rawValue].formatted()) in \($0.name)" }.joined(separator: " and ")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "square.on.square")
            Text("Some bookmarks are there twice, side by side (\(places)). Only one of each is synced. If Bookmark Sync also runs on another Mac, that is why: one Mac is enough, so quit it there. Then you can delete the second copies.")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
    }
}

private struct StartChoices: View {
    let sync: SyncController
    let previews: [FirstSync: SyncController.Preview]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Nothing changes until you pick one. Both browsers are backed up first.").foregroundStyle(.secondary).padding(.bottom, 10)
            row(.merge, "Merge both", "Keeps every bookmark from both browsers.", "Merge")
            row(.keepSafari, "Make Chrome match Safari", "Deletes what is only in Chrome.", "Match Safari…")
            row(.keepChrome, "Make Safari match Chrome", "Deletes what is only in Safari.", "Match Chrome…")
        }
    }

    private func row(_ mode: FirstSync, _ title: String, _ detail: String, _ button: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                if let preview = previews[mode] {
                    HStack(spacing: 16) {
                        ForEach(Side.allCases, id: \.self) { side in
                            HStack(spacing: 6) {
                                Image(nsImage: Browser.icon(side)).resizable().frame(width: 16, height: 16).accessibilityLabel(side.name)
                                ChangeCounts(counts: preview.counts[side.rawValue], side: side, inWords: true)
                            }
                        }
                    }
                    .font(.callout)
                }
            }
            Spacer()
            if mode == .merge {
                Button(button) { choose(mode) }.buttonStyle(.borderedProminent).controlSize(.large)
            } else {
                Button(button) { choose(mode) }.buttonStyle(.bordered).controlSize(.large)
            }
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
    }

    private func choose(_ mode: FirstSync) {
        // The side that loses what only it has.
        let side: Side? = switch mode { case .merge: nil; case .keepSafari: .chrome; case .keepChrome: .safari }
        guard let side else { return sync.firstSync(mode) }
        let n = previews[mode]?.counts[side.rawValue][.delete] ?? 0
        let deleted = n == 0 ? "Nothing needs to be deleted." : "\(n.formatted()) \(n == 1 ? "item that is" : "items that are") only in \(side.name) will be deleted."
        confirm("Make \(side.name) match \(side.other.name)?", "\(deleted) Both browsers are backed up first.", "Make \(side.name) Match") { sync.firstSync(mode) }
    }
}

/// Bookmarks that are gone from one browser: put them back, or delete them from the other as well.
private struct Missing: View {
    let sync: SyncController
    let side: Side
    let items: [SyncRecord.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("If you didn't remove them, \(side.name) may have been signed out or reset. They are still in \(side.other.name).").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(items.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(items[i].title.isEmpty ? "Untitled" : items[i].title).lineLimit(1)
                            if let url = items[i].url { Text(url).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(height: min(CGFloat(items.count) * 42 + 24, 220))
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            HStack {
                Spacer()
                Button("Delete from \(side.other.name)…", role: .destructive) {
                    confirm("Delete \(items.count.formatted()) bookmarks from \(side.other.name)?", "They disappeared from \(side.name). \(side.other.name) is backed up first.", "Delete") {
                        sync.approveDeletions(from: side, count: items.count)
                    }
                }
                .buttonStyle(.bordered)
                Button("Restore in \(side.name)") { sync.restoreDeleted() }.buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding(16)
    }
}

/// Asks first. If it deletes bookmarks, Cancel is the default button.
@MainActor
func confirm(_ title: String, _ detail: String, _ action: String, deletes: Bool = true, then go: @escaping @MainActor () -> Void) {
    let alert = NSAlert()
    alert.alertStyle = deletes ? .warning : .informational
    alert.messageText = title
    alert.informativeText = detail
    let button = alert.addButton(withTitle: action), cancel = alert.addButton(withTitle: "Cancel")
    if deletes {
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
    }
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
        if alert.runModal() == .alertFirstButtonReturn { go() }
        return
    }
    alert.beginSheetModal(for: window) { answer in
        if answer == .alertFirstButtonReturn { MainActor.assumeIsolated { go() } }
    }
}

// MARK: - Recent changes

/// The bookmarks that changed last. The sidebar lists whole syncs; this looks inside them, except the
/// first sync and big ones, which would push out everything else.
private struct RecentChanges: View {
    let records: [SyncRecord]
    let open: (Page) -> Void

    private enum Entry: Identifiable {
        case sync(SyncRecord)
        case item(SyncRecord, SyncRecord.Row)

        var id: String {
            switch self {
            case .sync(let r): r.id.uuidString
            case .item(let r, let row): "\(r.id) \(row.id)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recent Changes").font(.headline).padding(.leading, 6)
            Panel {
                let entries = self.entries
                if entries.isEmpty {
                    Text("When a sync changes a bookmark, it shows up here.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(entries) { entry in
                            row(entry)
                            if entry.id != entries.last?.id { Divider().padding(.leading, 52).padding(.trailing, 12) }
                        }
                    }
                    .padding(6)
                }
            }
        }
    }

    private var entries: [Entry] {
        Array(records.prefix(6).flatMap { r -> [Entry] in
            if r.firstSync != nil || r.rows.count > 5 { return [.sync(r)] }
            return r.rows.map { .item(r, $0) }
        }.prefix(6))
    }

    @ViewBuilder private func row(_ entry: Entry) -> some View {
        switch entry {
        case .sync(let record):
            ChangeRow(symbol: "square.stack.3d.up.fill", color: .blue, title: record.headline, date: record.date) {
                HStack(spacing: 12) {
                    ForEach(Side.allCases.filter { record.counts(on: $0).values.contains { $0 > 0 } }, id: \.self) { side in
                        HStack(spacing: 5) {
                            Image(nsImage: Browser.icon(side)).resizable().frame(width: 14, height: 14).accessibilityLabel(side.name)
                            ChangeCounts(counts: record.counts(on: side), side: side, inWords: true)
                        }
                    }
                }
            } open: { open(.record(record.id)) }
        case .item(let record, let row):
            let tone = Tone(row.sides[row.changed.rawValue])
            let place = row.item?.url.flatMap { URL(string: $0)?.host() } ?? (row.kind == .folder ? "Folder" : nil)
            ChangeRow(symbol: tone.symbol, color: tone.color, title: row.title, date: record.date) {
                Text([row.sentence, place].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
            } open: { open(.record(record.id)) }
        }
    }
}

private struct ChangeRow<Detail: View>: View {
    let symbol: String, color: Color
    let title: String, date: Date
    @ViewBuilder let detail: Detail
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(color)
                    .frame(width: 28, height: 28).background(color.opacity(0.18), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    detail.font(.callout)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Text(RecordRow.when(date)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onHover { hovering = $0 }
        .help("Show this sync")
    }
}
