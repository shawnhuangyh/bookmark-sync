import AppKit
import Combine
import SwiftUI
import SyncCore

/// The menu bar item: how things stand, then quick actions, the latest changes, and the app itself.
/// Anything to read or decide is in the main window. The menu is rebuilt from `SyncController` when it opens and while it is open.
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
        item.button?.appearsDisabled = sync.status == .waitingForChrome && look.action == nil
        // Rebuilding drops the highlight, so only do it when something visible changed.
        if isOpen, signature(look) != shown { build() }
    }

    /// Before the first sync there is nothing to compare, and the steps of the setup name the browsers.
    private var browsers: [BrowserLook] { sync.isSetUp ? Side.allCases.map { BrowserLook($0, sync) } : [] }

    private func signature(_ look: StatusLook) -> [String] {
        [look.title, look.detail ?? "", look.action ?? "", "\(sync.paused) \(sync.canSyncNow)", updates.waiting ?? ""]
            + browsers.map { "\($0.count ?? -1) \($0.note)" } + recent.map(\.id.uuidString)
    }

    private func build() {
        let look = StatusLook(sync)
        shown = signature(look)
        menu.removeAllItems()

        // As high as it gets at its own width, but it follows a menu that is wider.
        let header = NSHostingController(rootView: MenuHeader(look: look, browsers: browsers))
        header.sizingOptions = []
        header.view.frame.size = NSSize(width: MenuHeader.width, height: header.sizeThatFits(in: NSSize(width: MenuHeader.width, height: 1000)).height)
        header.view.autoresizingMask = .width
        let top = NSMenuItem()
        top.view = header.view
        menu.addItem(top)

        menu.addItem(.separator())
        addActions(look)

        if !recent.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Recent Changes"))
            for record in recent { menu.addItem(item(for: record)) }
        }

        menu.addItem(.separator())
        if let version = updates.waiting {
            menu.addItem(ActionItem("Update to \(version)…") { [updates] in updates.check() })
        }
        menu.addItem(ActionItem("Open Bookmark Sync", key: "o") { [window] in window.show() })
        menu.addItem(ActionItem("Settings…", key: ",") { [window] in window.show(.settings) })
        menu.addItem(ActionItem("Quit Bookmark Sync", key: "q") { NSApp.terminate(nil) })
    }

    /// First what helps in this state, in place of a Sync Now that would do nothing.
    private func addActions(_ look: StatusLook) {
        if let action = look.action {
            menu.addItem(ActionItem(action) { [window] in window.show(.overview) })
        } else if !sync.paused {
            switch sync.status {
            case .waitingForChrome:
                menu.addItem(ActionItem("Open Chrome") { [sync] in sync.openChrome() })
            case .problem:
                menu.addItem(ActionItem("Try Again", key: "r") { [sync] in sync.syncNow() })
            default:
                let now = ActionItem("Sync Now", key: "r") { [sync] in sync.syncNow() }
                now.isEnabled = sync.canSyncNow
                menu.addItem(now)
            }
        }
        if sync.paused {
            menu.addItem(ActionItem("Resume Syncing") { [sync] in sync.paused = false })
        } else if sync.isSetUp {
            menu.addItem(ActionItem("Pause Syncing") { [sync] in sync.paused = true })
        }
    }

    /// One bookmark by its title, a bigger sync by how much it changed.
    private func item(for record: SyncRecord) -> ActionItem {
        let row = record.firstSync == nil && record.rows.count == 1 ? record.rows.first : nil
        let failed = row == nil && record.failures > 0 ? "\(record.failures.formatted()) failed" : nil
        let detail = [row?.sentence, RecordRow.when(record.date), failed].compactMap { $0 }.joined(separator: " · ")
        let item = ActionItem(Self.short(row?.title ?? record.headline), detail: detail) { [window] in window.show(.record(record.id)) }
        let tone = row.map { Tone($0.sides[$0.changed.rawValue]) }
        item.image = Self.mark(tone?.symbol ?? "arrow.triangle.2.circlepath", tone?.color ?? .blue)
        // Commands go without images, as macOS 27 has it. These tell what was done.
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        return item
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

    /// Under the signs and icons in the header, and the text next to it under the text there. White on a
    /// colour, as anything else is lost in the blue of a chosen item.
    private static func mark(_ symbol: String, _ color: Color) -> NSImage {
        let look = NSImage.SymbolConfiguration(pointSize: 20, weight: .medium).applying(.init(paletteColors: [.white, NSColor(color)]))
        let sign = NSImage(systemSymbolName: symbol + ".circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(look)
        return NSImage(size: NSSize(width: MenuHeader.icon + MenuHeader.gap - 6, height: 24), flipped: false) { space in // AppKit adds 6.
            guard let sign else { return false }
            sign.draw(in: NSRect(x: (MenuHeader.icon - sign.size.width) / 2, y: space.midY - sign.size.height / 2, width: sign.size.width, height: sign.size.height))
            return true
        }
    }

    /// A long bookmark title would stretch the whole menu. Measured, as characters differ a lot in width.
    private static func short(_ text: String) -> String {
        let line = text.prefix(200).split(whereSeparator: \.isNewline).joined(separator: " ")
        func fits(_ s: String) -> Bool { (s as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width <= MenuHeader.text }
        if fits(line) { return line }
        var cut = line
        while !cut.isEmpty, !fits(cut + "…") { cut.removeLast() }
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }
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

/// The state of the sync, and of each browser below it.
private struct MenuHeader: View {
    static let width: CGFloat = 330, margin: CGFloat = 16, icon: CGFloat = 28, gap: CGFloat = 8
    /// What a menu item with an image has for its title: AppKit keeps room for shortcuts next to all of them.
    static var text: CGFloat { width - 2 * margin - icon - gap - 48 }
    let look: StatusLook
    let browsers: [BrowserLook]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            line {
                Image(systemName: look.sign)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: Self.icon, height: Self.icon)
                    .background(look.tint.gradient, in: Circle())
            } text: {
                Text(look.title).font(.system(size: 13, weight: .semibold))
                if let detail = look.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            ForEach(browsers, id: \.side) { browser in
                line {
                    Image(nsImage: Browser.icon(browser.side)).resizable().frame(width: 26, height: 26)
                } text: {
                    HStack {
                        Text(browser.side.name)
                        Spacer()
                        if let count = browser.count { Text(count.formatted()).monospacedDigit().foregroundStyle(.secondary) }
                    }
                    .font(.system(size: 13))
                    HStack(spacing: 4) {
                        Image(systemName: browser.symbol).foregroundStyle(browser.tint)
                        Text(browser.note).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11))
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, Self.margin)
        .padding(.vertical, 6)
        .frame(minWidth: Self.width, maxWidth: .infinity, alignment: .leading)
    }

    private func line(@ViewBuilder icon: () -> some View, @ViewBuilder text: () -> some View) -> some View {
        HStack(spacing: Self.gap) {
            icon().frame(width: Self.icon)
            VStack(alignment: .leading, spacing: 1, content: text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
