// Read-only: shows what a first sync would do, without changing either browser.
import Foundation
import SyncCore

struct File: Decodable {
    struct N: Decodable { var id: String; var type: String; var name: String; var url: String?; var children: [N]? }
    var roots: [String: N]
}
func convert(_ n: File.N) -> Node { Node(id: n.id, kind: n.type == "url" ? .bookmark : .folder, title: n.name, url: n.url, children: n.children?.map(convert)) }

let profile = CommandLine.arguments.dropFirst().first ?? "Default"
do {
    let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: Paths.chrome.appending(path: "\(profile)/Bookmarks")))
    var other = (f.roots["other"]?.children ?? []).map(convert)
    if let m = f.roots["synced"], m.children?.isEmpty == false { var x = convert(m); x.title = "Mobile Bookmarks"; x.permanent = true; other.append(x) }
    let chrome = FlatTree(bar: (f.roots["bookmark_bar"]?.children ?? []).map(convert), other: other)
    let safari = try SafariStore().snapshot().tree
    print("Safari: \(safari.bookmarkCount) bookmarks   Chrome: \(chrome.bookmarkCount) bookmarks")
    for mode in FirstSync.allCases {
        let p = Merger.merge(base: Baseline(), safari: safari, chrome: chrome, options: .init(firstSync: mode))
        print("\n\(mode.rawValue)")
        for s in Side.allCases { print("  \(s.name): \(p.count(.create, on: s)) added, \(p.count(.update, on: s)) edited, \(p.count(.move, on: s)) moved, \(p.count(.delete, on: s)) deleted") }
    }
} catch { print("Error: \(error.localizedDescription)"); exit(1) }
