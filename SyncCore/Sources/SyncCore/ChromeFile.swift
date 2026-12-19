import Foundation

/// Reads a Chrome profile's bookmarks straight from disk, for read-only previews. The app reads and
/// writes Chrome only through the extension: Chrome keeps its bookmarks in memory and overwrites this
/// file, and Chrome Sync never sees edits made to it from outside.
public enum ChromeFile {
    public struct Unreadable: LocalizedError { public let errorDescription: String? }

    /// Signed in without full Chrome Sync, Chrome keeps the account's bookmarks (the ones that sync,
    /// and the ones the extension uses) in `AccountBookmarks`, apart from the device-only `Bookmarks`.
    public static func tree(profile: URL) throws -> FlatTree {
        for name in ["AccountBookmarks", "Bookmarks"] {
            let url = profile.appending(path: name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let roots = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).roots
            guard roots.bar != nil || roots.other != nil else { continue }
            var other = (roots.other?.children ?? []).map(convert)
            if let m = roots.mobile, m.children?.isEmpty == false {
                var folder = convert(m)
                folder.title = "Mobile Bookmarks"
                folder.permanent = true
                other.append(folder)
            }
            return FlatTree(bar: (roots.bar?.children ?? []).map(convert), other: other)
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: profile.path)) ?? []
        let encrypted = names.contains { $0.hasPrefix("Encrypted") && $0.contains("Bookmarks") }
        throw Unreadable(errorDescription: encrypted
            ? "Chrome keeps the bookmarks in \(profile.path) encrypted, so they can't be read from disk."
            : "There are no Chrome bookmarks in \(profile.path).")
    }

    private struct File: Decodable {
        struct Item: Decodable { var id: String; var type: String; var name: String; var url: String?; var children: [Item]? }
        struct Roots: Decodable {
            var bar: Item?, other: Item?, mobile: Item?
            enum CodingKeys: String, CodingKey { case bar = "bookmark_bar", other, mobile = "synced" }
        }
        var roots: Roots
    }

    private static func convert(_ n: File.Item) -> Node {
        Node(id: n.id, kind: n.type == "url" ? .bookmark : .folder, title: n.name, url: n.url, children: n.children?.map(convert))
    }
}
