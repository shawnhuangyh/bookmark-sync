import SwiftUI
import SyncCore

/// How the current state reads, in the menu and in the main window alike. The menu shows nothing more;
/// what to do about a state is in the window (`OverviewView`).
struct StatusLook {
    /// The menu bar symbol; `nil` means the app's own (`StatusMenu.glyph`).
    var bar: String?
    /// The sign between the browsers in the window.
    var sign: String
    var tint: Color
    var title: String, detail: String?
    /// The menu item that opens the window, for a state that waits for the user.
    var action: String?

    @MainActor init(_ sync: SyncController) {
        func set(_ bar: String?, _ sign: String, _ tint: Color, _ title: String, _ detail: String? = nil, action: String? = nil) -> StatusLook {
            .init(bar: bar, sign: sign, tint: tint, title: title, detail: detail, action: action)
        }
        if let step = SetupStep(sync) {
            self = set("exclamationmark.triangle", "link", .blue, "Set up Bookmark Sync", "Step \(step.rawValue) of \(SetupStep.allCases.count): \(step.title)", action: "Continue Setup…")
            return
        }
        self = switch sync.status {
        case .starting:
            set(nil, "ellipsis", .gray, "Starting…", "Reading bookmarks.")
        case .syncing:
            set("arrow.triangle.2.circlepath", "arrow.triangle.2.circlepath", .blue, "Syncing…", "Copying changes between Safari and Chrome.")
        case .upToDate:
            set(nil, "checkmark", .green, "Safari and Chrome match", Self.upToDateDetail(sync))
        case .collecting where sync.rest != nil:
            set(nil, "ellipsis", .blue, "Taking a short break", "Syncs again at \(sync.rest!.formatted(date: .omitted, time: .shortened)). Another Mac may be syncing the same bookmarks.")
        case .collecting:
            set(nil, "ellipsis", .blue, "Changes are waiting in Chrome", "They sync together after \(Self.time(sync.quiet)) without edits.")
        case .paused:
            set("pause.circle", "pause.fill", .orange, "Syncing is paused", "Changes made now will sync when you resume.")
        case .waitingForChrome where sync.extensionMissing:
            set("exclamationmark.triangle", "puzzlepiece.extension.fill", .orange, "The Chrome extension isn't connected", "Chrome is open, but nothing syncs without the extension.", action: "Connect the Extension…")
        case .waitingForChrome:
            set(nil, "hourglass", .gray, "Waiting for Chrome", "Changes in Safari are kept until Chrome opens.")
        case .needsAccess:
            set("exclamationmark.triangle", "lock.fill", .orange, "Can't read Safari's bookmarks", "Turn Full Disk Access back on for Bookmark Sync, then reopen it.", action: "Restore Access…")
        case .needsFirstSync:
            set("exclamationmark.triangle", "arrow.left.arrow.right", .blue, "New Chrome profile", "Choose how to start syncing it.", action: "Choose How to Start…")
        case .needsApproval(let side, let missing):
            set("exclamationmark.triangle", "questionmark", .orange, "\(missing.count.formatted()) bookmarks disappeared from \(side.name)", "Nothing syncs until you decide what to do with them.", action: "Review Missing Bookmarks…")
        case .problem(let text):
            set("exclamationmark.triangle", "exclamationmark", .red, "Couldn't sync", text)
        }
    }

    /// "30 seconds", "1 minute"
    static func time(_ seconds: Int) -> String {
        let (n, unit) = seconds % 60 == 0 ? (seconds / 60, "minute") : (seconds, "second")
        return "\(n) \(unit)\(n == 1 ? "" : "s")"
    }

    @MainActor private static func upToDateDetail(_ sync: SyncController) -> String {
        let checked = sync.lastSync.map { ["Last checked at \($0.formatted(date: .omitted, time: .shortened))"] } ?? []
        let refused = Side.allCases.filter { sync.refused[$0.rawValue] > 0 }.map { side in
            let n = sync.refused[side.rawValue]
            return "\(side.name) doesn't accept \(n.formatted()) \(n == 1 ? "bookmark" : "bookmarks")"
        }
        return (checked + refused).joined(separator: " · ")
    }

    private init(bar: String?, sign: String, tint: Color, title: String, detail: String?, action: String?) {
        self.bar = bar; self.sign = sign; self.tint = tint
        self.title = title; self.detail = detail; self.action = action
    }
}

/// How one browser stands: its card in the window, and its line in the menu.
struct BrowserLook {
    let side: Side
    /// Bookmarks in it when last read.
    let count: Int?
    let note: String, symbol: String
    let tint: Color

    @MainActor init(_ side: Side, _ sync: SyncController) {
        self.side = side
        count = sync.counts[side.rawValue]
        (note, symbol, tint) = side == .safari ? Self.safari(sync) : sync.chromeConnected
            ? ("Connected", "checkmark.circle.fill", .green) : (sync.extensionMissing ? "No extension" : "Not connected", "bolt.horizontal.circle", .orange)
    }

    @MainActor private static func safari(_ sync: SyncController) -> (String, String, Color) {
        if sync.status == .needsAccess { return ("No access", "lock.circle.fill", .orange) }
        switch sync.iCloud {
        case .off: return ("Not in iCloud", "icloud.slash", .secondary)
        case .upToDate: return ("iCloud is up to date", "checkmark.icloud.fill", .green)
        case .uploading(let n): return ("Uploading \(changes(n)) to iCloud", "arrow.clockwise.icloud.fill", .blue)
        case .waiting(let n, nil): return ("\(changes(n)) waiting for iCloud", "icloud.and.arrow.up", .secondary)
        case .waiting(let n, let retry?): return ("\(changes(n)) for iCloud, next try at \(retry.formatted(date: .omitted, time: .shortened))", "exclamationmark.icloud.fill", .orange)
        }
    }

    private static func changes(_ n: Int) -> String { n == 1 ? "1 change" : "\(n.formatted()) changes" }
}

/// What's left to do before the first sync.
enum SetupStep: Int, CaseIterable {
    case access = 1, chrome, start

    /// `nil` once a first sync has been done, and while there's nothing for the user to do.
    @MainActor init?(_ sync: SyncController) {
        guard !sync.isSetUp else { return nil }
        switch sync.status {
        case .needsAccess: self = .access
        case .waitingForChrome: self = .chrome
        case .needsFirstSync: self = .start
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .access: "Allow access to Safari's bookmarks"
        case .chrome: "Connect Chrome"
        case .start: "Choose how to start"
        }
    }
}
