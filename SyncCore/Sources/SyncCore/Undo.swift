import Foundation

/// Takes back what one sync did, or some of it, in both browsers. It is carried out by the next sync
/// (`MergeOptions.undo`), so backups, retries and edits made meanwhile work as in any other.
///
/// It goes by what the browsers have now. A title, URL or folder that was changed again since stays as it is,
/// and so does an added item that was: that is newer work. A folder that is needed and gone is made again.
public struct Undo: Sendable {
    public var record: SyncRecord
    /// The rows to take back, by ID; `nil` means all. A folder takes along what is in it.
    public var rows: Set<String>?
    public init(_ record: SyncRecord, rows: Set<String>? = nil) { self.record = record; self.rows = rows }

    public struct Outcome: Sendable {
        /// The rows this takes back. The others failed, were changed again, or are back already.
        public fileprivate(set) var rows = Set<String>()
        /// How many bookmarks this deletes from both browsers, and how many it puts back.
        public fileprivate(set) var deleted = 0, restored = 0
        /// The bookmarks as they are to be, and the pairs that are different from now.
        fileprivate(set) var entries: [String: Entry] = [:]
        fileprivate(set) var order: [String: [String]] = [:]
        fileprivate(set) var touched = Set<String>()
    }

    /// `now` is what both browsers have. `spare` are empty browser-owned folders, which only one of them has.
    public func outcome(on now: Baseline) -> Outcome { outcome(on: now, spare: [:]) }
    func outcome(on now: Baseline, spare: [String: Entry]) -> Outcome {
        var work = Work(self, now, spare)
        work.run()
        return work.out
    }
}

extension SyncRecord.Row {
    var isAdded: Bool { sides.contains { $0.verbs.contains(.create) } }
    var isDeleted: Bool { sides.contains { $0.verbs.contains(.delete) } }
    fileprivate var failed: Bool { sides.contains { $0.error != nil } }
}

/// A folder's items as a ring through `""`, which stands for its start and its end. Taking items out and
/// putting them in stays cheap in a folder of thousands.
private struct Siblings {
    private var next = ["": ""], previous = ["": ""]

    init(_ items: [String] = []) { for i in items { append(i) } }
    var isEmpty: Bool { next[""] == "" }
    var items: [String] {
        var out: [String] = [], i = next[""]!
        while i != "" { out.append(i); i = next[i]! }
        return out
    }
    func contains(_ item: String) -> Bool { next[item] != nil }
    func before(_ item: String) -> String? { previous[item] }
    mutating func append(_ item: String) { insert(item, after: previous[""]!) }
    mutating func insert(_ item: String, after a: String) {
        guard next[item] == nil, let b = next[a] else { return }
        next[a] = item; previous[item] = a
        next[item] = b; previous[b] = item
    }
    mutating func remove(_ item: String) {
        guard item != "", let a = previous[item], let b = next[item] else { return }
        next[a] = b; previous[b] = a
        next[item] = nil; previous[item] = nil
    }
}

private struct Work {
    private struct Look: Hashable { var kind: Kind; var title: String; var url: String? }

    private let record: SyncRecord
    private let rows: [String: SyncRecord.Row]
    private var wanted: Set<String>
    private let start: Baseline, spare: [String: Entry]
    private let urlKey = URLKey()
    var out = Undo.Outcome()
    private var lists: [String: Siblings] = [:]
    /// What is in a folder now, by what it looks like. Folders that are put back or made again are added.
    private var looks: [String: [Look: String]] = [:]
    /// Deleted items that are there again as another pair, such as one that the user has added by hand.
    private var again: [String: String] = [:]
    private var arriving: [(pair: String, folder: String, was: SyncRecord.Place?)] = []

    init(_ undo: Undo, _ now: Baseline, _ spare: [String: Entry]) {
        record = undo.record
        rows = Dictionary(record.rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        start = now
        self.spare = spare
        out.entries = now.entries
        out.order = now.order
        wanted = undo.rows ?? Set(rows.keys)
        // Rows come after the one of their folder.
        for r in undo.rows == nil ? [] : record.rows where wanted.contains(r.folder) {
            guard let f = rows[r.folder] else { continue }
            if f.isDeleted && r.isDeleted || f.isAdded && (r.isAdded || r.sides.contains { $0.movedFrom != nil }) { wanted.insert(r.id) }
        }
    }

    mutating func run() {
        let all = record.rows.filter { wanted.contains($0.id) && !$0.failed }, added = all.filter(\.isAdded)
        // First, so what gets its old title back isn't mistaken for something to put back.
        for r in all where !r.isAdded && !r.isDeleted { edit(r) }
        var blocked: [SyncRecord.Row] = []
        for r in all { if r.isDeleted { _ = restore(r) } else if !r.isAdded, !move(r) { blocked.append(r) } }
        // Two folders that were put into each other the other way round: one has to get out first.
        while case let left = blocked.filter({ !move($0) }), left.count < blocked.count { blocked = left }
        let receiving = Set(arriving.map(\.folder))
        for r in added.reversed() { // What is in a folder goes before the folder.
            guard isNew(r), let e = out.entries[r.id], e.parent == r.folder, unchanged(r, e) else { continue }
            if e.kind == .folder, !list(r.id).isEmpty || receiving.contains(r.id) { continue }
            _ = list(e.parent)
            lists[e.parent]!.remove(r.id)
            lists[r.id] = nil
            out.entries[r.id] = nil
            out.order[r.id] = nil
            if e.kind == .bookmark { out.deleted += 1 }
            done(r.id)
        }
        arrange()
        for (folder, l) in lists { out.order[folder] = l.items }
    }

    private mutating func done(_ pair: String) { out.rows.insert(pair); out.touched.insert(pair) }

    /// Added by the user, as opposed to by a first sync, or by putting it back in one browser.
    private func isNew(_ r: SyncRecord.Row) -> Bool { r.isAdded && record.firstSync == nil && r.again != true }

    /// About to go from its folder.
    private func isLeaving(_ pair: String) -> Bool {
        guard wanted.contains(pair), let r = rows[pair], !r.failed else { return false }
        return isNew(r) || r.sides.contains { $0.movedFrom != nil }
    }

    /// Still as the sync left it.
    private func unchanged(_ r: SyncRecord.Row, _ e: Entry) -> Bool {
        (0...1).allSatisfy { s in
            guard let now = e.sides[s], let then = r.sides[s].after else { return true }
            return now.title == then.title && now.url == then.url
        }
    }

    // MARK: Folders

    private mutating func list(_ folder: String) -> Siblings {
        if let l = lists[folder] { return l }
        let l = Siblings((start.order[folder] ?? []).filter { start.entries[$0]?.parent == folder })
        lists[folder] = l
        return l
    }

    private mutating func find(_ look: Look, in folder: String) -> String? {
        if looks[folder] == nil {
            var all: [Look: String] = [:]
            for pair in list(folder).items.filter({ !isLeaving($0) }) + spare.keys.filter({ spare[$0]!.parent == folder }) {
                guard let e = out.entries[pair] ?? spare[pair] else { continue }
                for case let side? in e.sides {
                    let l = Look(kind: e.kind, title: side.title, url: urlKey(side.url))
                    if all[l] == nil { all[l] = pair }
                }
            }
            looks[folder] = all
        }
        return looks[folder]![look]
    }

    /// A browser-owned folder that was empty is wanted after all.
    private mutating func use(_ pair: String) {
        guard out.entries[pair] == nil, let e = spare[pair] else { return }
        out.entries[pair] = e
        _ = list(e.parent)
        lists[e.parent]!.append(pair)
        out.touched.insert(pair)
    }

    /// The folder `pair`, or the one at `path`. Neither may lead into `item`, which is to go in there.
    private mutating func folder(_ pair: String?, _ path: [String], for item: String) -> String {
        if let pair {
            if RootRef.all.contains(pair) || out.entries[pair]?.kind == .folder { return pair }
            if let other = again[pair] { return other }
            if let r = rows[pair], r.kind == .folder, r.isDeleted, !r.failed { return restore(r) }
        }
        var at = path.first.flatMap { RootRef.all.contains($0) ? $0 : nil } ?? RootRef.other
        for (i, title) in path.enumerated().dropFirst() {
            let look = Look(kind: .folder, title: title)
            if let there = find(look, in: at), there != item {
                use(there)
                at = there
                continue
            }
            let new = i == path.count - 1 ? pair ?? UUID().uuidString : UUID().uuidString
            out.entries[new] = Entry(kind: .folder, parent: at, sides: [SideInfo(id: "", title: title), SideInfo(id: "", title: title)])
            out.touched.insert(new)
            _ = list(at)
            lists[at]!.append(new)
            looks[at]![look] = new
            at = new
        }
        return at
    }

    // MARK: One row

    /// Puts a deleted item back. Returns its pair, or that of the one that is in its place already.
    private mutating func restore(_ r: SyncRecord.Row) -> String {
        if let other = again[r.id] { return other }
        guard out.entries[r.id] == nil, let s = r.sides.firstIndex(where: { $0.verbs.contains(.delete) }), let item = r.sides[s].before else { return r.id }
        let parent = folder(r.folder, record.folders[r.folder]?[s] ?? [], for: r.id)
        let look = Look(kind: r.kind, title: item.title, url: urlKey(item.url))
        if let there = find(look, in: parent) {
            use(there)
            again[r.id] = there
            return there
        }
        let sides = (0...1).map { k in r.sides[k].before ?? item }
        out.entries[r.id] = Entry(kind: r.kind, parent: parent, sides: sides.map { SideInfo(id: "", title: $0.title, url: $0.url) })
        if r.kind == .folder { looks[parent]![look] = r.id } else { out.restored += 1 }
        arriving.append((r.id, parent, r.was))
        done(r.id)
        return r.id
    }

    private mutating func edit(_ r: SyncRecord.Row) {
        guard let e = out.entries[r.id] else { return }
        /// What each browser had, if the sync changed it and nobody did since.
        func old<T: Equatable>(_ value: (SyncRecord.Item) -> T) -> [T]? {
            let changed = (0...1).filter { s in
                guard r.sides[s].verbs.contains(.update), let a = r.sides[s].before, let b = r.sides[s].after else { return false }
                return value(a) != value(b)
            }
            guard let first = changed.first else { return nil }
            for s in 0...1 {
                guard let now = e.sides[s], let then = r.sides[s].after else { continue }
                if value(SyncRecord.Item(title: now.title, url: now.url)) != value(then) { return nil }
            }
            return (0...1).map { value(r.sides[changed.contains($0) ? $0 : first].before!) }
        }
        if let title = old(\.title) {
            for s in 0...1 { out.entries[r.id]!.sides[s]?.title = title[s] }
            done(r.id)
        }
        if let url = old(\.url) {
            for s in 0...1 { out.entries[r.id]!.sides[s]?.url = url[s] }
            done(r.id)
        }
    }

    /// `false` if the old folder is inside this one now.
    private mutating func move(_ r: SyncRecord.Row) -> Bool {
        guard let e = out.entries[r.id], e.parent == r.folder, let s = r.sides.firstIndex(where: { $0.verbs.contains(.move) }) else { return true }
        var to = e.parent
        if let from = r.sides[s].movedFrom {
            to = folder(r.was?.folder, from, for: r.id)
            var up: String? = to
            while let p = up, p != r.id { up = out.entries[p]?.parent }
            if up != nil { return false }
        }
        // Only sorted, and it isn't known how, or it is there already.
        if to == e.parent {
            guard let was = r.was, was.folder == to, let after = spot(was, in: to), list(to).before(r.id) != after else { return true }
        }
        out.entries[r.id]!.parent = to
        _ = list(e.parent)
        lists[e.parent]!.remove(r.id)
        arriving.append((r.id, to, r.was))
        done(r.id)
        return true
    }

    // MARK: Order

    /// What this one came after, of the items now in the folder. `""` is the start.
    private mutating func spot(_ was: SyncRecord.Place, in folder: String) -> String? {
        let l = list(folder)
        /// The nearest one still there, past those that went in the same sync. `nil` if one went at another time.
        func nearest(_ step: (SyncRecord.Place) -> String?) -> String? {
            var at = was
            for _ in 0...rows.count {
                guard let p = step(at) else { return "" }
                if l.contains(again[p] ?? p) { return again[p] ?? p }
                guard let w = rows[p]?.was, w.folder == was.folder else { return nil }
                at = w
            }
            return nil
        }
        return nearest(\.previous) ?? nearest(\.next).flatMap(l.before)
    }

    /// Puts everything that was taken out or put back in its old place, each after the one before it.
    private mutating func arrange() {
        func key(_ folder: String, _ item: String?) -> String { folder + "\n" + (item ?? "") }
        var follower: [String: Int] = [:], waiting = Set<String>()
        for (i, a) in arriving.enumerated() {
            guard let was = a.was else { continue }
            follower[key(a.folder, was.previous)] = i
            waiting.insert(key(a.folder, a.pair))
        }
        var placed = Set<Int>()
        for (i, a) in arriving.enumerated() {
            guard let was = a.was, was.previous.map({ !waiting.contains(key(a.folder, $0)) }) ?? true else { continue }
            var next: Int? = i
            while let n = next, placed.insert(n).inserted {
                let b = arriving[n], after = spot(b.was!, in: b.folder)
                if let after { lists[b.folder]!.insert(b.pair, after: after) } else { lists[b.folder]!.append(b.pair) }
                next = follower[key(b.folder, b.pair)]
            }
        }
        for (i, a) in arriving.enumerated() where !placed.contains(i) {
            _ = list(a.folder)
            lists[a.folder]!.append(a.pair)
        }
    }
}
