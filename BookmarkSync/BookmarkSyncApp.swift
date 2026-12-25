import AppKit

@main
enum BookmarkSyncApp {
    static func main() {
        MainActor.assumeIsolated {
            let delegate = AppDelegate()
            NSApplication.shared.delegate = delegate
            withExtendedLifetime(delegate) { NSApplication.shared.run() }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var sync = SyncController()
    private lazy var updates = Updates()
    private lazy var window = MainWindow(sync: sync, updates: updates)
    private var menu: StatusMenu?
    private var notifier: Notifier?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = mainMenu()
        menu = StatusMenu(sync: sync, updates: updates, window: window)
        notifier = Notifier(sync: sync, window: window)
        // Opened by the user rather than at login: show something. Setup can't wait for either.
        if !Self.openedAtLogin || !sync.isSetUp { window.show() }
    }

    /// Opening the app again, from Finder or the Dock, brings up its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.show()
        return false
    }

    /// Meaningful only in `applicationDidFinishLaunching`, while the event that opened the app is current.
    private static var openedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Seen only while the main window is open. It also gives that window ⌘W and the editing shortcuts
    /// for its search field.
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = menu
            main.addItem(top)
            return menu
        }
        _ = add("Bookmark Sync", [
            item("About Bookmark Sync", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            ActionItem("Check for Updates…") { [updates] in updates.check() }, .separator(),
            ActionItem("Settings…", key: ",") { [window] in window.show(.settings) }, .separator(),
            item("Hide Bookmark Sync", #selector(NSApplication.hide(_:)), "h"), .separator(),
            item("Quit Bookmark Sync", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"), .separator(),
            ActionItem("Find in History…", key: "f") { [window] in window.search() },
        ])
        NSApp.windowsMenu = add("Window", [ActionItem("Overview", key: "0") { [window] in window.show(.overview) }, .separator(), item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Close", #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
}
