import Foundation

public enum Kind: String, Codable, Sendable { case folder, bookmark }

/// Index of a browser in every two-element `sides` array.
public enum Side: Int, Codable, CaseIterable, Sendable {
    case safari = 0, chrome = 1
    public var other: Side { self == .safari ? .chrome : .safari }
    public var name: String { self == .safari ? "Safari" : "Chrome" }
}

/// The two containers both browsers have. They are never created, renamed or deleted.
public enum RootRef {
    public static let bar = "root:bar"      // Chrome Bookmarks Bar  <-> Safari Favorites
    public static let other = "root:other"  // Chrome Other Bookmarks <-> Safari top level
    public static let all = [bar, other]
}

public struct Node: Codable, Equatable, Sendable {
    public var id: String
    public var kind: Kind
    public var title: String
    public var url: String?
    /// A browser-owned folder (Chrome's Mobile Bookmarks, Safari's Bookmarks Menu). Its contents
    /// sync, but the folder itself can't be renamed, moved or deleted on that side. Reported even when
    /// empty (the browsers hide it then), and copied to the other browser only once it holds something.
    public var permanent: Bool?
    public var children: [Node]?

    public init(id: String, kind: Kind, title: String, url: String? = nil, permanent: Bool? = nil, children: [Node]? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.url = url
        self.permanent = permanent; self.children = children
    }
}

public struct FlatNode: Equatable, Sendable {
    public var id: String
    public var kind: Kind
    public var title: String
    public var url: String?
    public var parent: String
    public var permanent: Bool
}

/// One browser's bookmarks, indexed by that browser's own IDs.
public struct FlatTree: Equatable, Sendable {
    public var nodes: [String: FlatNode] = [:]
    public var children: [String: [String]] = [RootRef.bar: [], RootRef.other: []]

    public init() {}

    public init(bar: [Node], other: [Node]) {
        add(bar, under: RootRef.bar)
        add(other, under: RootRef.other)
    }

    private mutating func add(_ list: [Node], under parent: String) {
        children[parent] = list.map(\.id)
        for n in list {
            nodes[n.id] = FlatNode(id: n.id, kind: n.kind, title: n.title, url: n.url, parent: parent, permanent: n.permanent ?? false)
            if n.kind == .folder { add(n.children ?? [], under: n.id) }
        }
    }

    public var bookmarkCount: Int { nodes.values.lazy.filter { $0.kind == .bookmark }.count }
}

/// What one browser held for a pair when we last synced. Kept per side because browsers normalise
/// values differently; comparing a side only with its own past avoids endless ping-pong.
public struct SideInfo: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var url: String?
}

public struct Entry: Codable, Equatable, Sendable {
    public var kind: Kind
    public var parent: String
    /// `nil` on a side means that browser refused the bookmark, not that it was deleted there.
    public var sides: [SideInfo?]
}

public struct Copy: Codable, Equatable, Sendable {
    /// The pair of the item it's a copy of.
    public var pair: String
    public var parent: String
    public var title: String
    public var url: String?
}

/// The last agreed state: the common ancestor for the three-way merge.
public struct Baseline: Codable, Equatable, Sendable {
    public var chromeInstance: String?
    public var entries: [String: Entry] = [:]
    public var order: [String: [String]] = [:]
    /// Items in each browser that a run couldn't copy to the other one. They are still to be copied, even if
    /// they look like something next to them. Not in older files.
    public var uncopied: [Set<String>]?
    /// The second copies in each browser, by their ID there (see `Merger.findTwins`), as the run left them. One
    /// that couldn't be changed along with its original no longer looks like it, and would be taken for new.
    public var copies: [[String: Copy]]?
    public init() {}
    public var isEmpty: Bool { entries.isEmpty }
}

public struct Op: Codable, Equatable, Sendable {
    public enum Verb: String, Codable, Sendable { case create, update, move, delete }
    public var verb: Verb
    /// The browser's own ID, or `new:<pair>` for something created in this run.
    public var ref: String
    public var kind: Kind
    public var parent: String?
    /// Place directly after this sibling; `nil` means first.
    public var after: String?
    public var title: String?
    public var url: String?

    public init(verb: Verb, ref: String, kind: Kind, parent: String? = nil, after: String? = nil, title: String? = nil, url: String? = nil) {
        self.verb = verb; self.ref = ref; self.kind = kind; self.parent = parent
        self.after = after; self.title = title; self.url = url
    }
}

public struct OpResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var id: String?
    public var title: String?
    public var url: String?
    public var error: String?
    /// Retrying can't help (for example, a URL the browser won't accept).
    public var permanent: Bool?

    public init(ok: Bool, id: String? = nil, title: String? = nil, url: String? = nil, error: String? = nil, permanent: Bool? = nil) {
        self.ok = ok; self.id = id; self.title = title; self.url = url; self.error = error; self.permanent = permanent
    }
    public static func failed(_ message: String, permanent: Bool = false) -> OpResult {
        OpResult(ok: false, error: message, permanent: permanent)
    }
}

/// Used only to recognise the same page in both browsers, never written back.
public func normalizedURL(_ raw: String?) -> String? {
    guard let raw else { return nil }
    guard var c = URLComponents(string: raw), let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return raw }
    c.scheme = scheme
    c.host = c.host?.lowercased()
    if c.path.isEmpty { c.path = "/" }
    return c.string ?? raw
}
