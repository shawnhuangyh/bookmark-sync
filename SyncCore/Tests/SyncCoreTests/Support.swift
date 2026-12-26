import Foundation
@testable import SyncCore

struct RNG: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
}

/// Mimics chrome.bookmarks: numeric IDs, normalised URLs, some URLs refused, only empty folders removable.
final class FakeChrome {
    var tree = FlatTree()
    var next = 100
    var failAfter = Int.max

    func id() -> String { next += 1; return String(next) }

    func place(_ id: String, _ parent: String, after: String?) {
        var kids = tree.children[parent]!
        if let after, let i = kids.firstIndex(of: after) { kids.insert(id, at: i + 1) } else if after == nil { kids.insert(id, at: 0) } else { kids.append(id) }
        tree.children[parent] = kids
        tree.nodes[id]!.parent = parent
    }
    func detach(_ id: String) { tree.children[tree.nodes[id]!.parent]!.removeAll { $0 == id } }

    func apply(_ ops: [Op]) -> [OpResult] {
        var made: [String: String] = [:]
        func r(_ s: String) -> String { made[s] ?? s }
        // Same rule as background.js: "after X" where X was refused means "after whatever X followed".
        var skipped: [String: String?] = [:]
        func resolveAfter(_ a: String?) -> String? { var a = a; while let x = a, let prev = skipped[x] { a = prev }; return a.map(r) }
        return ops.enumerated().map { i, op in
            if i >= failAfter { return .failed("disconnected") }
            switch op.verb {
            case .create:
                if op.url?.hasPrefix("bad:") == true { skipped[op.ref] = .some(op.after); return .failed("Invalid URL.", permanent: true) }
                guard tree.children[r(op.parent!)] != nil else { return .failed("no parent") }
                let n = id(), u = normalizedURL(op.url)
                tree.nodes[n] = FlatNode(id: n, kind: op.kind, title: op.title!, url: u, parent: "", permanent: false)
                if op.kind == .folder { tree.children[n] = [] }
                place(n, r(op.parent!), after: resolveAfter(op.after))
                made[op.ref] = n
                return OpResult(ok: true, id: n, title: op.title, url: u)
            case .update:
                guard tree.nodes[op.ref] != nil else { return .failed("missing") }
                if op.url?.hasPrefix("bad:") == true { return .failed("Invalid URL.", permanent: true) }
                tree.nodes[op.ref]!.title = op.title!; tree.nodes[op.ref]!.url = normalizedURL(op.url)
                return OpResult(ok: true, title: op.title, url: normalizedURL(op.url))
            case .move:
                var up = r(op.parent!)
                while let n = tree.nodes[up] { precondition(up != op.ref, "move into itself"); up = n.parent }
                detach(op.ref); place(op.ref, r(op.parent!), after: resolveAfter(op.after))
                return OpResult(ok: true)
            case .delete:
                guard tree.nodes[op.ref] != nil else { return OpResult(ok: true) }
                guard (tree.children[op.ref] ?? []).isEmpty else { return .failed("not empty") }
                detach(op.ref); tree.nodes[op.ref] = nil; tree.children[op.ref] = nil
                return OpResult(ok: true)
            }
        }
    }
}

enum Fixture {
    static func sync() -> [String: Any] { ["ServerID": UUID().uuidString, "Data": Data([1, 2, 3])] }
    static func leaf(_ t: String, _ u: String) -> [String: Any] {
        ["WebBookmarkType": "WebBookmarkTypeLeaf", "WebBookmarkUUID": UUID().uuidString, "URLString": u, "URIDictionary": ["title": t], "Sync": sync()]
    }
    static func list(_ t: String, _ c: [[String: Any]] = [], hidden: Bool = false) -> [String: Any] {
        var d: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "WebBookmarkUUID": UUID().uuidString, "Title": t, "Children": c, "Sync": sync()]
        if hidden { d["ShouldOmitFromUI"] = true }
        return d
    }
    static func make(bar: [[String: Any]] = [], menu: [[String: Any]] = [], other: [[String: Any]] = [], state: Int = 3, icloud: Bool = true) throws -> SafariStore {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bsync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let proxy: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeProxy", "WebBookmarkUUID": UUID().uuidString, "Title": "History"]
        let root: [String: Any] = [
            "WebBookmarkFileVersion": 1, "WebBookmarkType": "WebBookmarkTypeList", "WebBookmarkUUID": UUID().uuidString, "Title": "",
            "Sync": icloud ? ["CloudKitMigrationState": state, "CloudKitDSIDAccountHash": Data(count: 20)] : [String: Any](),
            "Children": [proxy, list("BookmarksBar", bar), list("BookmarksMenu", menu), list("com.apple.ReadingList", [leaf("later", "https://later.example/")], hidden: true)] + other,
        ]
        let url = dir.appending(path: "Bookmarks.plist")
        try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0).write(to: url)
        return SafariStore(url: url, lockTimeout: 0.3)
    }
}

extension SafariStore {
    var plist: NSDictionary { NSDictionary(contentsOf: url)! }
    var journal: [NSDictionary] { (plist["Sync"] as! NSDictionary)["Changes"] as? [NSDictionary] ?? [] }
    @discardableResult func edit(_ ops: [Op]) throws -> [OpResult] { try apply(ops, expecting: snapshot().fingerprint) { _ in } }
}

/// Comparable outline, without bookmarks Chrome can't store and empty browser-owned folders.
func outline(_ t: FlatTree) -> [String] {
    var out: [String] = []
    func go(_ p: String, _ d: String) {
        for id in t.children[p] ?? [] {
            let n = t.nodes[id]!
            if n.url?.hasPrefix("bad:") == true || n.permanent && t.children[id]!.isEmpty { continue }
            out.append("\(d)\(n.title)|\(normalizedURL(n.url) ?? "folder")")
            go(id, d + "  ")
        }
    }
    for r in RootRef.all { out.append(r); go(r, "  ") }
    return out
}

/// What is in an outline and in which folders, but not how often or in what order.
func places(_ outline: [String]) -> Set<String> {
    var path: [String] = []
    return Set(outline.map { line in
        let title = line.drop { $0 == " " }
        path = path.prefix((line.count - title.count) / 2) + [String(title)]
        return path.joined(separator: "/")
    })
}

final class World {
    let safari: SafariStore
    let chrome = FakeChrome()
    var base = Baseline()
    /// What the last `sync()` did, as the app records it.
    var record: SyncRecord?
    /// There are second copies, which only one browser has.
    var twins = false
    init(_ s: SafariStore) { safari = s }

    @discardableResult func sync(_ options: MergeOptions = .init()) throws -> MergePlan {
        let s = try safari.snapshot(), c = chrome.tree
        let plan = Merger.merge(base: base, safari: s.tree, chrome: c, options: options)
        let results = [try safari.apply(plan.ops[0], expecting: s.fingerprint) { _ in }, chrome.apply(plan.ops[1])]
        let r = SyncRecord(plan: plan, safari: s.tree, chrome: c, results: results, firstSync: options.firstSync)
        precondition(Set(r.rows.map(\.id)) == Set(plan.opPairs.joined()), "the record must show every changed item")
        precondition(r.rows.allSatisfy { r.folders[$0.folder] != nil }, "every row needs its folder's path")
        record = r
        twins = plan.twins.contains { !$0.isEmpty }
        base = Merger.nextBaseline(plan: plan, results: results, chromeInstance: nil)
        return plan
    }
    /// Exactly the same, unless there are second copies.
    func same(_ a: [String], _ b: [String]) -> Bool { twins ? places(a) == places(b) : a == b }
    var s: [String] { outline(try! safari.snapshot().tree) }
    var c: [String] { outline(chrome.tree) }
    func safariID(_ title: String) -> String { try! safari.snapshot().tree.nodes.values.first { $0.title == title }!.id }
    func chromeID(_ title: String) -> String { chrome.tree.nodes.values.first { $0.title == title }!.id }
}

/// `FUZZ_SEEDS` sets how many. `FUZZ_FROM` starts at a later one, so a long run can be split over several processes.
var fuzzSeeds: Range<Int> {
    let env = ProcessInfo.processInfo.environment, from = Int(env["FUZZ_FROM"] ?? "") ?? 0
    return from..<(from + (Int(env["FUZZ_SEEDS"] ?? "") ?? 150))
}

func randomEdits(_ t: FlatTree, _ g: inout RNG, count: Int, refusable: Bool, menu: Bool = false, alike: Bool = false, run: ([Op]) throws -> FlatTree) rethrows {
    var t = t
    for _ in 0..<count {
        let ids = t.nodes.keys.filter { !t.nodes[$0]!.permanent }.sorted()
        let folders = RootRef.all + (menu ? t.nodes.keys.sorted() : ids).filter { t.nodes[$0]!.kind == .folder }
        let p = folders.randomElement(using: &g)!, after = ([nil] + (t.children[p] ?? []).map { $0 as String? }).randomElement(using: &g)!
        let n = Int.random(in: 0..<40, using: &g)
        let pick = ids.randomElement(using: &g)
        /// Nothing in the folder looks like this already, unless `alike`.
        func free(_ title: String, in folder: String) -> Bool { alike || !t.children[folder]!.contains { t.nodes[$0]!.title == title } }
        switch Int.random(in: 0..<10, using: &g) {
        case 0..<3: if free("b\(n)", in: p) { t = try run([Op(verb: .create, ref: "new:q", kind: .bookmark, parent: p, after: after, title: "b\(n)", url: refusable && n < 3 ? "bad:x" : "https://s\(n).example")]) }
        case 3: if free("f\(n % 6)", in: p) { t = try run([Op(verb: .create, ref: "new:q", kind: .folder, parent: p, after: after, title: "f\(n % 6)")]) }
        case 4, 5: if let x = pick, free("e\(n)", in: t.nodes[x]!.parent) { let k = t.nodes[x]!.kind; t = try run([Op(verb: .update, ref: x, kind: k, title: "e\(n)", url: k == .folder ? nil : "https://e\(n).example/")]) }
        case 6, 7:
            guard let x = pick, after != x, t.nodes[x]!.parent == p || free(t.nodes[x]!.title, in: p) else { continue }
            var up = p, bad = false
            while let m = t.nodes[up] { if up == x { bad = true }; up = m.parent }
            if !bad { t = try run([Op(verb: .move, ref: x, kind: t.nodes[x]!.kind, parent: p, after: after)]) }
        default:
            guard let x = pick else { continue }
            var all: [String] = []
            func go(_ i: String) { all.append(i); (t.children[i] ?? []).forEach(go) }
            go(x)
            t = try run(all.reversed().map { Op(verb: .delete, ref: $0, kind: t.nodes[$0]!.kind) })
        }
    }
}
