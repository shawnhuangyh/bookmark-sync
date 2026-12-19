// Read-only: shows what a first sync would do, without changing either browser.
import Foundation
import SyncCore

let profile = CommandLine.arguments.dropFirst().first ?? "Default"
do {
    let chrome = try ChromeFile.tree(profile: Paths.chrome.appending(path: profile))
    let safari = try SafariStore().snapshot().tree
    print("Safari: \(safari.bookmarkCount) bookmarks   Chrome: \(chrome.bookmarkCount) bookmarks")
    for mode in FirstSync.allCases {
        let p = Merger.merge(base: Baseline(), safari: safari, chrome: chrome, options: .init(firstSync: mode))
        print("\n\(mode.rawValue)")
        for s in Side.allCases { print("  \(s.name): \(p.count(.create, on: s)) added, \(p.count(.update, on: s)) edited, \(p.count(.move, on: s)) moved, \(p.count(.delete, on: s)) deleted") }
    }
} catch { print("Error: \(error.localizedDescription)"); exit(1) }
