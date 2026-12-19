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
                if SetupStep(sync) == nil { recent }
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
                case .problem: Button("Try Again") { sync.syncSoon(after: 0) }
                case .needsAccess: Button("Open Full Disk Access Settings…") { sync.openAccessSettings() }
                case .waitingForChrome:
                    Button("Open Chrome") { sync.openChrome() }
                    Text("Already open? Check that the BookmarkSync extension is turned on.").font(.callout).foregroundStyle(.secondary)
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
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recent Changes").font(.headline).padding(.leading, 6)
            Panel {
                if history.records.isEmpty {
                    Text("Each sync that changes a bookmark shows up here.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(20)
                } else {
                    let records = history.records.prefix(5)
                    VStack(spacing: 0) {
                        ForEach(records) { record in
                            RecentRow(record: record) { open(.record(record.id)) }
                            if record.id != records.last?.id { Divider().padding(.horizontal, 12) }
                        }
                    }
                    .padding(6)
                }
            }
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
private struct Ambience: View {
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
                BrowserCard(side: .safari, count: sync.counts[0], note: safariNote.text, symbol: safariNote.symbol, ok: safariNote.ok)
                Spacer().frame(width: gap(sync.status != .needsAccess))
                sign.zIndex(1)
                Spacer().frame(width: gap(sync.chromeConnected))
                BrowserCard(side: .chrome, count: sync.counts[1], note: sync.chromeConnected ? "Connected" : "Not connected",
                            symbol: sync.chromeConnected ? "checkmark.circle.fill" : "bolt.horizontal.circle", ok: sync.chromeConnected)
            }
        }
    }

    private func gap(_ linked: Bool) -> CGFloat { linked && !sync.paused ? 4 : 26 }

    private var sign: some View {
        Image(systemName: look.sign)
            .font(.system(size: 22, weight: .bold))
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.bounce, value: sync.lastSync)
            .foregroundStyle(.white)
            .frame(width: 50, height: 50)
            .background(look.tint.gradient, in: Circle()) // Not a glass tint: that goes grey in an inactive window.
            .padding(8)
            .glass(in: Circle())
            .accessibilityLabel(look.title)
    }

    private var safariNote: (text: String, symbol: String, ok: Bool) {
        if sync.status == .needsAccess { return ("No access", "lock.circle.fill", false) }
        switch sync.iCloud {
        case .off: return ("On this Mac", "checkmark.circle.fill", true)
        case .upToDate: return ("iCloud is up to date", "checkmark.icloud.fill", true)
        case .uploading(let n): return ("Uploading \(Self.changes(n)) to iCloud", "arrow.clockwise.icloud.fill", true)
        case .waiting(let n, nil): return ("\(Self.changes(n)) waiting for iCloud", "icloud.and.arrow.up", true)
        case .waiting(let n, let retry?): return ("\(Self.changes(n)) for iCloud, next try at \(retry.formatted(date: .omitted, time: .shortened))", "exclamationmark.icloud.fill", false)
        }
    }

    private static func changes(_ n: Int) -> String { n == 1 ? "1 change" : "\(n.formatted()) changes" }
}

private struct BrowserCard: View {
    let side: Side
    let count: Int?
    let note: String, symbol: String
    let ok: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: Browser.icon(side)).resizable().frame(width: 56, height: 56)
            VStack(spacing: 2) {
                Text(side.name).font(.headline)
                Text(count.map { $0 == 1 ? "1 bookmark" : "\($0.formatted()) bookmarks" } ?? "–").monospacedDigit().contentTransition(.numericText())
            }
            Label { Text(note).foregroundStyle(.secondary) } icon: { Image(systemName: symbol).foregroundStyle(ok ? Color.green : .orange) }
                .font(.callout)
                .lineLimit(2)
                .multilineTextAlignment(.center)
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
            Text("In System Settings, turn on BookmarkSync under Full Disk Access. Then reopen the app.").foregroundStyle(.secondary)
            Button("Open Full Disk Access Settings…") { sync.openAccessSettings() }.buttonStyle(.borderedProminent).controlSize(.large)
        case .chrome:
            Text("In Chrome, open chrome://extensions, turn on Developer mode, and drag in the extension folder.").foregroundStyle(.secondary).textSelection(.enabled)
            Button("Show Extension Folder") { sync.revealExtension() }.buttonStyle(.borderedProminent).controlSize(.large)
        case .start:
            if case .needsFirstSync(let previews) = sync.status { StartChoices(sync: sync, previews: previews) }
        }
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
        confirmDeletion("Make \(side.name) match \(side.other.name)?", "\(deleted) Both browsers are backed up first.", "Make \(side.name) Match") { sync.firstSync(mode) }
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
                    confirmDeletion("Delete \(items.count.formatted()) bookmarks from \(side.other.name)?", "They disappeared from \(side.name). \(side.other.name) is backed up first.", "Delete") {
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

/// Asks before something that deletes bookmarks. Cancel is the default button.
@MainActor
private func confirmDeletion(_ title: String, _ detail: String, _ action: String, then go: @escaping @MainActor () -> Void) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = detail
    let button = alert.addButton(withTitle: action)
    button.hasDestructiveAction = true
    button.keyEquivalent = ""
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
        if alert.runModal() == .alertFirstButtonReturn { go() }
        return
    }
    alert.beginSheetModal(for: window) { answer in
        if answer == .alertFirstButtonReturn { MainActor.assumeIsolated { go() } }
    }
}

// MARK: - Recent changes

private struct RecentRow: View {
    let record: SyncRecord
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                RecordRow(record: record)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onHover { hovering = $0 }
    }
}
