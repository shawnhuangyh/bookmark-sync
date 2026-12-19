import AppKit
import Combine
import SwiftUI
import SyncCore

/// The menu bar item: a standard menu, rebuilt from `SyncController` when it opens and while it is open.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    struct Look { let symbol: String; let tint: Color; let title: String; let detail: String? }

    private let sync: SyncController
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var isOpen = false
    private var shown: String?
    private var observation: AnyCancellable?
    private lazy var historyWindow = HistoryWindow(history: sync.history)

    init(sync: SyncController) {
        self.sync = sync
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        // `objectWillChange` fires before the change lands, so look again on the next turn of the run loop.
        observation = sync.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { build() }
    func menuWillOpen(_ menu: NSMenu) { isOpen = true }
    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    private func refresh() {
        let look = Self.look(sync.status, lastSync: sync.lastSync)
        item.button?.image = NSImage(systemSymbolName: Self.barSymbol(sync.status), accessibilityDescription: "BookmarkSync: \(look.title)")
        // Rebuilding closes an open submenu, so only do it when something visible changed.
        if isOpen, signature() != shown { build() }
    }

    private func signature() -> String {
        let minute = Int((sync.lastSync?.timeIntervalSince1970 ?? 0) / 60)
        return "\(sync.status)|\(sync.paused)|\(sync.launchAtLogin)|\(minute)|\(sync.activity.count)|\(sync.activity.first?.id.uuidString ?? "")"
    }

    // MARK: - Building

    private func build() {
        shown = signature()
        menu.removeAllItems()
        menu.addItem(Self.hosted(StatusHeader(look: Self.look(sync.status, lastSync: sync.lastSync))))

        let choices = stateItems()
        if !choices.isEmpty {
            menu.addItem(.separator())
            choices.forEach(menu.addItem)
        }

        menu.addItem(.separator())
        let now = ActionItem("Sync Now", key: "r") { [sync] in sync.syncSoon(after: 0) }
        now.isEnabled = !sync.paused && sync.status != .syncing
        menu.addItem(now)
        menu.addItem(ActionItem("Pause Syncing", on: sync.paused) { [sync] in sync.paused.toggle() })

        menu.addItem(.separator())
        let history = NSMenuItem(title: "History", action: nil, keyEquivalent: "")
        history.submenu = historyMenu()
        menu.addItem(history)

        menu.addItem(.separator())
        menu.addItem(ActionItem("Open at Login", on: sync.launchAtLogin) { [sync] in sync.launchAtLogin.toggle() })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit BookmarkSync", key: "q") { NSApp.terminate(nil) })
    }

    /// What the current state asks the user to do.
    private func stateItems() -> [NSMenuItem] {
        switch sync.status {
        case .needsAccess:
            return [ActionItem("Open Full Disk Access Settings…") { [sync] in sync.openAccessSettings() }]
        case .waitingForChrome:
            return [ActionItem("Show Extension Folder") { [sync] in sync.revealExtension() }]
        case .needsFirstSync(let preview):
            return [
                ActionItem("Merge Both", detail: preview[.merge]) { [sync] in sync.firstSync(.merge) },
                ActionItem("Make Chrome Match Safari…", detail: preview[.keepSafari]) { [sync] in
                    if Self.confirm("Make Chrome match Safari?", "\(preview[.keepSafari] ?? "")\n\nBookmarks that are only in Chrome will be deleted. Both browsers are backed up first.", "Make Chrome Match") {
                        sync.firstSync(.keepSafari)
                    }
                },
                ActionItem("Make Safari Match Chrome…", detail: preview[.keepChrome]) { [sync] in
                    if Self.confirm("Make Safari match Chrome?", "\(preview[.keepChrome] ?? "")\n\nBookmarks that are only in Safari will be deleted. Both browsers are backed up first.", "Make Safari Match") {
                        sync.firstSync(.keepChrome)
                    }
                },
            ]
        case .needsApproval(let side, let count):
            return [
                ActionItem("Restore Them in \(side.name)") { [sync] in sync.restoreDeleted() },
                ActionItem("Delete Them from \(side.other.name)…") { [sync] in
                    if Self.confirm("Delete \(count) bookmarks from \(side.other.name)?", "They disappeared from \(side.name). If you didn't remove them, \(side.name) may have been signed out or reset. \(side.other.name) is backed up first.", "Delete") {
                        sync.approveDeletions(from: side, count: count)
                    }
                },
            ]
        default:
            return []
        }
    }

    private func historyMenu() -> NSMenu {
        let history = NSMenu()
        history.autoenablesItems = false
        history.addItem(ActionItem("Show All History…", key: "y") { [weak self] in self?.historyWindow.show() })
        history.addItem(.separator())
        if sync.activity.isEmpty {
            let none = NSMenuItem(title: "No Activity Yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            history.addItem(none)
            history.addItem(.separator())
        } else {
            for a in sync.activity {
                if let record = a.record {
                    let item = NSMenuItem()
                    item.view = ClickableRow(text: a.text, date: a.date) { [weak self] in self?.historyWindow.show(record) }
                    history.addItem(item)
                } else {
                    history.addItem(Self.hosted(HistoryRow(text: a.text, date: a.date)))
                }
            }
            history.addItem(.separator())
            history.addItem(ActionItem("Clear History") { [sync] in sync.clearHistory() })
        }
        history.addItem(ActionItem("Show Backups in Finder") { [sync] in sync.openBackups() })
        return history
    }

    // MARK: - Presentation

    static func look(_ status: SyncController.Status, lastSync: Date?) -> Look {
        switch status {
        case .starting:
            return Look(symbol: "ellipsis.circle.fill", tint: .gray, title: "Starting…", detail: nil)
        case .syncing:
            return Look(symbol: "arrow.triangle.2.circlepath.circle.fill", tint: .blue, title: "Syncing…", detail: nil)
        case .upToDate:
            return Look(symbol: "checkmark.circle.fill", tint: .green, title: "Safari and Chrome match",
                        detail: lastSync.map { "Last checked at \($0.formatted(date: .omitted, time: .shortened))" })
        case .paused:
            return Look(symbol: "pause.circle.fill", tint: .orange, title: "Syncing is paused", detail: "Changes made now will sync when you resume.")
        case .needsAccess:
            return Look(symbol: "lock.circle.fill", tint: .orange, title: "Allow access to Safari bookmarks",
                        detail: "Turn on BookmarkSync under Full Disk Access, then reopen the app.")
        case .waitingForChrome:
            return Look(symbol: "hourglass.circle.fill", tint: .gray, title: "Waiting for Chrome",
                        detail: "Open Chrome to sync. Safari changes are kept until then. First time? Turn on Developer mode in chrome://extensions and drag in the extension folder.")
        case .needsFirstSync:
            return Look(symbol: "arrow.left.arrow.right.circle.fill", tint: .blue, title: "Choose how to start",
                        detail: "Nothing changes until you pick one. Both browsers are backed up first.")
        case .needsApproval(let side, let count):
            return Look(symbol: "exclamationmark.circle.fill", tint: .orange, title: "\(count) bookmarks disappeared from \(side.name)",
                        detail: "Restore them, or delete them from \(side.other.name) too. If you didn't remove them, \(side.name) may have been signed out or reset.")
        case .problem(let text):
            return Look(symbol: "exclamationmark.circle.fill", tint: .red, title: "Couldn't sync", detail: text)
        }
    }

    static func barSymbol(_ status: SyncController.Status) -> String {
        switch status {
        case .starting, .upToDate: "bookmark"
        case .syncing: "arrow.triangle.2.circlepath"
        case .paused: "pause.circle"
        case .waitingForChrome: "bookmark.slash"
        default: "exclamationmark.triangle"
        }
    }

    private static func hosted(_ view: some View) -> NSMenuItem {
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        let item = NSMenuItem()
        item.view = host
        return item
    }

    /// Asks before something that deletes bookmarks. Cancel is the default button.
    private static func confirm(_ title: String, _ detail: String, _ action: String) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        let go = alert.addButton(withTitle: action)
        go.hasDestructiveAction = true
        go.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// A menu item that runs a closure.
private final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, key: String = "", on: Bool? = nil, detail: String? = nil, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        if let on { state = on ? .on : .off }
        if let detail {
            if #available(macOS 14.4, *) { subtitle = detail } else { toolTip = detail }
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// AppKit sends menu actions on the main thread.
    @objc private func run() { MainActor.assumeIsolated { handler() } }
}

// MARK: - Views

private struct StatusHeader: View {
    let look: StatusMenu.Look

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: look.symbol)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, look.tint)
                .font(.system(size: 26))
            VStack(alignment: .leading, spacing: 2) {
                Text(look.title).font(.system(size: 13, weight: .semibold))
                if let detail = look.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, look.detail == nil ? 5 : 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: 300, alignment: .leading)
    }
}

private struct HistoryRow: View {
    let text: String
    let date: Date
    var highlighted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(text).font(.system(size: 13)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            Text(Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 11))
                .foregroundStyle(highlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .frame(width: 320, alignment: .leading)
    }
}

/// A History row that opens its sync in the History window. Menu items with a view get no highlight
/// or clicks from AppKit, so the row draws the highlight and handles the click itself.
private final class ClickableRow: NSView {
    private let host: NSHostingView<HistoryRow>
    private let text: String, date: Date
    private let action: @MainActor () -> Void
    private var highlighted = false

    init(text: String, date: Date, action: @escaping @MainActor () -> Void) {
        self.text = text
        self.date = date
        self.action = action
        host = NSHostingView(rootView: HistoryRow(text: text, date: date))
        host.frame.size = host.fittingSize
        super.init(frame: host.frame)
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { highlight(true) }
    override func mouseExited(with event: NSEvent) { highlight(false) }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseUp(with event: NSEvent) {
        var menu = enclosingMenuItem?.menu
        while let up = menu?.supermenu { menu = up }
        menu?.cancelTracking()
        highlight(false)
        // Once the menu has closed.
        DispatchQueue.main.async { [action] in MainActor.assumeIsolated { action() } }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard highlighted else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
    }

    private func highlight(_ on: Bool) {
        guard on != highlighted else { return }
        highlighted = on
        host.rootView = HistoryRow(text: text, date: date, highlighted: on)
        needsDisplay = true
    }
}
