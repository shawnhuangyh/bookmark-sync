import AppKit
import Combine
import SwiftUI
import SyncCore

/// The menu bar item: how things stand and quick actions. Anything to read or decide is in the main window.
/// The menu is rebuilt from `SyncController` when it opens and while it is open.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let sync: SyncController
    private let updates: Updates
    private let window: MainWindow
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var isOpen = false
    private var shown: [String] = []
    private var observation: AnyCancellable?

    init(sync: SyncController, updates: Updates, window: MainWindow) {
        self.sync = sync
        self.updates = updates
        self.window = window
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        // `objectWillChange` fires before the change lands, so look again on the next turn of the run loop.
        observation = sync.objectWillChange.merge(with: sync.history.objectWillChange, updates.objectWillChange).sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { build() }
    func menuWillOpen(_ menu: NSMenu) { isOpen = true }
    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    private var recent: ArraySlice<SyncRecord> { sync.history.records.prefix(3) }

    private func refresh() {
        let look = StatusLook(sync)
        let image = look.bar.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) } ?? Self.glyph
        image.accessibilityDescription = "Bookmark Sync: \(look.title)"
        item.button?.image = image
        item.button?.appearsDisabled = sync.status == .waitingForChrome
        // Rebuilding drops the highlight, so only do it when something visible changed.
        if isOpen, signature(look) != shown { build() }
    }

    private func signature(_ look: StatusLook) -> [String] {
        [look.title, look.detail ?? "", look.action ?? "", "\(sync.paused) \(sync.canSyncNow)", updates.waiting ?? ""] + recent.map(\.id.uuidString)
    }

    private func build() {
        let look = StatusLook(sync)
        shown = signature(look)
        menu.removeAllItems()

        let header = NSHostingView(rootView: StatusHeader(look: look))
        header.frame.size = header.fittingSize
        let top = NSMenuItem()
        top.view = header
        menu.addItem(top)
        if let action = look.action {
            menu.addItem(ActionItem(action) { [window] in window.show(.overview) })
        }

        menu.addItem(.separator())
        menu.addItem(ActionItem("Open Bookmark Sync", key: "o") { [window] in window.show() })
        let now = ActionItem("Sync Now", key: "r") { [sync] in sync.syncSoon(after: 0) }
        now.isEnabled = sync.canSyncNow
        menu.addItem(now)
        menu.addItem(ActionItem(sync.paused ? "Resume Syncing" : "Pause Syncing") { [sync] in sync.paused.toggle() })

        if !recent.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Recent Changes"))
            for record in recent {
                let when = record.date.formatted(Calendar.current.isDateInToday(record.date) ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute())
                menu.addItem(ActionItem(Self.short(record.headline), detail: when) { [window] in window.show(.record(record.id)) })
            }
        }

        menu.addItem(.separator())
        if let version = updates.waiting {
            menu.addItem(ActionItem("Update to \(version)…") { [updates] in updates.check() })
        }
        menu.addItem(ActionItem("Settings…", key: ",") { [window] in window.show(.settings) })
        menu.addItem(ActionItem("Quit Bookmark Sync", key: "q") { NSApp.terminate(nil) })
    }

    /// The app icon's two bookmarks, one behind the other.
    private static let glyph: NSImage = {
        func ribbon(_ x: CGFloat, _ y: CGFloat, grown g: CGFloat = 0) -> NSBezierPath {
            let r = NSRect(x: x, y: y, width: 8, height: 12.5).insetBy(dx: -g, dy: -g), path = NSBezierPath()
            path.move(to: NSPoint(x: r.minX, y: r.minY))
            path.line(to: NSPoint(x: r.minX, y: r.maxY - 2))
            path.appendArc(from: NSPoint(x: r.minX, y: r.maxY), to: NSPoint(x: r.minX + 2, y: r.maxY), radius: 2)
            path.line(to: NSPoint(x: r.maxX - 2, y: r.maxY))
            path.appendArc(from: NSPoint(x: r.maxX, y: r.maxY), to: NSPoint(x: r.maxX, y: r.maxY - 2), radius: 2)
            path.line(to: NSPoint(x: r.maxX, y: r.minY))
            path.line(to: NSPoint(x: r.midX, y: r.minY + 3.2))
            path.close()
            return path
        }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            ribbon(3, 4).fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            ribbon(7, 1.5, grown: 1.2).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            ribbon(7, 1.5).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// A long bookmark title would stretch the whole menu.
    private static func short(_ text: String) -> String { text.count > 44 ? text.prefix(28) + "…" + text.suffix(15) : text }
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, key: String = "", detail: String? = nil, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        if let detail {
            if #available(macOS 14.4, *) { subtitle = detail } else { toolTip = detail }
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// AppKit sends menu actions on the main thread.
    @objc private func run() { MainActor.assumeIsolated { handler() } }
}

private struct StatusHeader: View {
    let look: StatusLook

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: look.sign)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(look.tint.gradient, in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(look.title).font(.system(size: 13, weight: .semibold))
                if let detail = look.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: 290, alignment: .leading)
    }
}
