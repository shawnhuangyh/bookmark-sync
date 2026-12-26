import Foundation

public enum FirstSync: String, Codable, CaseIterable, Sendable { case merge, keepSafari, keepChrome }

public struct MergeOptions: Sendable {
    /// Wins when both browsers changed the same thing differently.
    public var prefer: Side = .safari
    /// Set only for the very first run, when there is no baseline.
    public var firstSync: FirstSync?
    /// Recreate things missing from one browser instead of deleting them from the other.
    public var restoreDeletions = false
    /// Take back what earlier runs did, one after the other, after merging whatever is new.
    public var undo: [Undo] = []
    public init(prefer: Side = .safari, firstSync: FirstSync? = nil, restoreDeletions: Bool = false, undo: [Undo] = []) {
        self.prefer = prefer; self.firstSync = firstSync; self.restoreDeletions = restoreDeletions; self.undo = undo
        if firstSync == .keepSafari { self.prefer = .safari }
        if firstSync == .keepChrome { self.prefer = .chrome }
    }
}

public struct MergePlan: Sendable {
    public struct Target: Sendable {
        var kind: Kind
        var parent: String
        var nodes: [FlatNode?]
        var want: [SideInfo]     // `id` unused here
        var include: [Bool]
        /// It was in both browsers before.
        var known = false
    }
    public internal(set) var ops: [[Op]] = [[], []]
    /// For each op, the pair it belongs to.
    var opPairs: [[String]] = [[], []]
    /// Each browser's IDs, mapped to pairs. A second copy has the pair of the item it looks like.
    var pairOf: [[String: String]] = [[:], [:]]
    /// The second copies in each browser (see `Merger.findTwins`).
    var twins: [Set<String>] = [[], []]
    var copies: [[String: Copy]] = [[:], [:]]
    /// How many bookmarks stay in each browser as a second copy, which the other one doesn't get.
    public var duplicates: [Int] { (0...1).map { s in twins[s].lazy.filter { targets[pairOf[s][$0]!]?.kind == .bookmark }.count } }
    var targets: [String: Target] = [:]
    var order: [String: [String]] = [:]
    /// The order each browser had before the run, for folders whose reordering fails.
    var oldOrder: [[String: [String]]] = [[:], [:]]
    /// Pairs being deleted, with the baseline entry to keep if that fails.
    var dropped: [String: Entry] = [:]
    /// The earlier run that this one takes back, and the pairs it deletes for that.
    var undid: UUID?
    var undone = Set<String>()

    public var isEmpty: Bool { ops[0].isEmpty && ops[1].isEmpty }
    /// Bookmarks to be deleted from a browser, except those the user asked for by taking back a sync.
    public func deletions(on side: Side) -> [Op] {
        zip(ops[side.rawValue], opPairs[side.rawValue]).filter { $0.verb == .delete && $0.kind == .bookmark && !undone.contains($1) }.map(\.0)
    }
    public func count(_ verb: Op.Verb, on side: Side) -> Int { ops[side.rawValue].lazy.filter { $0.verb == verb }.count }
}

public enum Merger {
    public static func merge(base: Baseline, safari: FlatTree, chrome: FlatTree, options: MergeOptions = .init()) -> MergePlan {
        let trees = [safari, chrome]
        let pref = options.prefer.rawValue
        let urlKey = URLKey()
        var pairOf = match(base: base, trees: trees, firstSync: options.firstSync != nil, urlKey: urlKey)

        // Whatever is still unmatched exists in one browser only. The first sync copies or replaces all of it.
        var twins: [Set<String>] = [[], []]
        if options.firstSync == nil {
            twins = findTwins(base: base, trees: trees, pairOf: &pairOf, urlKey: urlKey)
            uncross(&pairOf, twins: twins, trees: trees, urlKey: urlKey)
        }
        for s in 0...1 { for id in trees[s].nodes.keys where pairOf[s][id] == nil { pairOf[s][id] = UUID().uuidString } }

        var nodes: [String: [FlatNode?]] = [:]
        for s in 0...1 { for (id, n) in trees[s].nodes where !twins[s].contains(id) { nodes[pairOf[s][id]!, default: [nil, nil]][s] = n } }

        // 1. Where does each pair live, and does it survive?
        var parent: [String: String] = [:]
        var keep = Set<String>()
        var include: [String: [Bool]] = [:]
        for (pair, n) in nodes {
            let e = base.entries[pair]
            let p = (0...1).map { s in n[s].map { pairOf[s][$0.parent]! } }
            include[pair] = [true, true]
            if let p0 = p[0], let p1 = p[1] {
                keep.insert(pair)
                let moved = [p0 != e?.parent, p1 != e?.parent]
                parent[pair] = moved[0] != moved[1] ? (moved[0] ? p0 : p1) : p[pref]!
                continue
            }
            let k = n[0] != nil ? 0 : 1, o = 1 - k
            parent[pair] = p[k]!
            guard let e else {
                // A browser-owned folder nobody uses. Something moved into it would still bring it back.
                if n[k]!.permanent, (trees[k].children[n[k]!.id] ?? []).isEmpty { continue }
                // New on one side. Dropped only if the user chose to replace this side at first sync.
                let replaced = (options.firstSync == .keepSafari && k == 1) || (options.firstSync == .keepChrome && k == 0)
                if !replaced { keep.insert(pair) }
                continue
            }
            let edited = e.sides[k].map { $0.title != n[k]!.title || $0.url != n[k]!.url } ?? true
            // Filed elsewhere by the user. Folders don't count, as they would survive without their contents.
            // A browser-owned folder that isn't in the baseline gets a new pair in every run. If the old
            // folder isn't there either, it may be the same one, and nothing was moved.
            let folder = trees[k].nodes[n[k]!.parent]
            let moved = n[k]!.kind == .bookmark && p[k]! != e.parent
                && (folder?.permanent != true || [p[k]!, e.parent].contains { RootRef.all.contains($0) || base.entries[$0] != nil })
            if e.sides[o] == nil {
                keep.insert(pair)
                include[pair]![o] = edited
            } else if options.restoreDeletions || edited || moved {
                keep.insert(pair) // An edit or a move beats a deletion: never lose the user's newer work.
            }
        }
        breakCycles(&parent, keep: keep, nodes: nodes, pairOf: pairOf, pref: pref)
        // A folder deleted in one browser stays if something that survives lives inside it.
        for pair in Array(keep) {
            var p = parent[pair]
            while let q = p, !RootRef.all.contains(q), keep.insert(q).inserted { p = parent[q] }
        }

        // 2. What should each surviving pair look like on each side?
        var plan = MergePlan()
        plan.pairOf = pairOf
        plan.twins = twins
        for s in 0...1 {
            for id in twins[s] {
                let n = trees[s].nodes[id]!
                plan.copies[s][id] = Copy(pair: pairOf[s][id]!, parent: pairOf[s][n.parent]!, title: n.title, url: n.url)
            }
        }
        for pair in keep {
            let n = nodes[pair]!, e = base.entries[pair]
            let t = resolve(n[0]?.title, n[1]?.title, e?.sides[0]?.title, e?.sides[1]?.title, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref, same: ==)
            let u = resolve(n[0]?.url, n[1]?.url, e?.sides[0]?.url, e?.sides[1]?.url, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref) { urlKey($0) == urlKey($1) }
            plan.targets[pair] = .init(kind: (n[0] ?? n[1])!.kind, parent: parent[pair]!, nodes: n,
                                       want: [SideInfo(id: "", title: t.0 ?? "", url: u.0), SideInfo(id: "", title: t.1 ?? "", url: u.1)],
                                       include: include[pair]!, known: e != nil)
        }
        func drop(_ pair: String) {
            let n = nodes[pair]!
            // Without an entry, this is something the user's first sync replaces. If deleting it fails, it
            // must look deleted from the other browser next time, not newly added to this one.
            let left = (n[0] ?? n[1])!
            var e = base.entries[pair] ?? Entry(kind: left.kind, parent: parent[pair]!, sides: n.map { SideInfo(id: $0?.id ?? "", title: left.title, url: left.url) })
            for s in 0...1 { if let n = n[s] { e.sides[s]?.id = n.id } } // Matched by content, it has a new one.
            plan.dropped[pair] = e
        }
        for pair in nodes.keys where !keep.contains(pair) { drop(pair) }

        // 3. Sibling order.
        var members: [String: Set<String>] = [:]
        for pair in keep { members[parent[pair]!, default: []].insert(pair) }
        var idOf: [[String: String]] = [[:], [:]]
        for s in 0...1 { for (id, pair) in pairOf[s] where !twins[s].contains(id) { idOf[s][pair] = id } }
        for (p, set) in members {
            let lists = (0...1).map { s in (idOf[s][p].flatMap { trees[s].children[$0] } ?? []).filter { !twins[s].contains($0) }.map { pairOf[s][$0]! }.filter(set.contains) }
            for s in 0...1 { plan.oldOrder[s][p] = lists[s] }
            plan.order[p] = mergeOrder(lists, base: base.order[p] ?? [], all: set, pref: pref)
        }

        // 4. What the user takes back, in both browsers.
        if !options.undo.isEmpty {
            var now = Baseline()
            for (pair, t) in plan.targets { now.entries[pair] = Entry(kind: t.kind, parent: t.parent, sides: (0...1).map { t.nodes[$0] != nil || t.include[$0] ? t.want[$0] : nil }) }
            now.order = plan.order
            var spare: [String: Entry] = [:]
            for (pair, n) in nodes where plan.targets[pair] == nil {
                guard let own = n[0] ?? n[1], own.permanent else { continue }
                let side = SideInfo(id: "", title: own.title)
                spare[pair] = Entry(kind: .folder, parent: parent[pair]!, sides: [side, side])
            }
            var touched = Set<String>()
            for undo in options.undo {
                let out = undo.outcome(on: now, spare: spare)
                now.entries = out.entries
                now.order = out.order
                touched.formUnion(out.touched)
                if !out.rows.isEmpty { plan.undid = undo.record.id }
            }
            for pair in touched {
                guard let e = now.entries[pair] else {
                    plan.targets[pair] = nil
                    if nodes[pair] != nil { plan.undone.insert(pair); drop(pair) }
                    continue
                }
                if plan.targets[pair] == nil {
                    plan.targets[pair] = .init(kind: e.kind, parent: e.parent, nodes: nodes[pair] ?? [nil, nil], want: e.sides.map { $0! }, include: [true, true])
                    plan.dropped[pair] = nil
                } else {
                    plan.targets[pair]!.parent = e.parent
                    for s in 0...1 { if let side = e.sides[s] { plan.targets[pair]!.want[s] = side } }
                }
            }
            plan.order = now.order
        }

        for s in 0...1 { generateOps(side: s, tree: trees[s], pairOf: pairOf[s], plan: &plan) }
        return plan
    }

    /// Build the next baseline from what actually happened. Anything that failed is recorded so that the
    /// next run sees the same difference and tries again.
    public static func nextBaseline(plan: MergePlan, results: [[OpResult]], chromeInstance: String?) -> Baseline {
        var out = Baseline()
        out.chromeInstance = chromeInstance
        out.order = plan.order
        // What each browser still has to do, by the kind of operation that failed there.
        var unmoved: [Set<String>] = [[], []], unedited: [Set<String>] = [[], []]
        var undeleted = Set<String>(), uncreated = Set<String>()
        var refused: [String: Int] = [:]
        /// What each browser stored for the items it created or updated.
        var stored: [[String: OpResult]] = [[:], [:]]
        var copies = plan.copies, deleted: [Set<String>] = [[], []]
        for s in 0...1 {
            for (i, op) in plan.ops[s].enumerated() {
                let pair = plan.opPairs[s][i]
                let r = i < results[s].count ? results[s][i] : .failed("not attempted")
                if copies[s][op.ref] != nil {
                    // What became of a second copy says nothing about the item itself.
                    if op.verb == .delete, !r.ok { undeleted.insert(pair) }
                    if op.verb == .update, r.ok { copies[s][op.ref]!.title = r.title ?? op.title ?? ""; copies[s][op.ref]!.url = r.url ?? op.url }
                    // Deleted, or it can't follow: then it's an item of its own from now on.
                    if op.verb == .delete ? r.ok : r.permanent == true { copies[s][op.ref] = nil }
                    continue
                }
                switch op.verb {
                case .create:
                    if r.ok { stored[s][pair] = r } else if op.kind == .bookmark, r.permanent == true { refused[pair] = s } else { uncreated.insert(pair) }
                case .update:
                    // An edit this browser will never take isn't in `unedited`: each side is recorded as it is,
                    // so they stay different without a retry on every run.
                    if r.ok { stored[s][pair] = r } else if r.permanent != true { unedited[s].insert(pair) }
                case .move:
                    if r.ok { continue }
                    unmoved[s].insert(pair)
                    // Had the new order been recorded, the browser that still has the old one would look
                    // like the one that was just reordered, and win. So would it with the order of the last
                    // baseline, if the user goes back to that one in the other browser.
                    if let t = plan.targets[pair], let n = t.nodes[s], plan.pairOf[s][n.parent] == t.parent { out.order[t.parent] = plan.oldOrder[s][t.parent] }
                case .delete:
                    if r.ok { deleted[s].insert(pair) } else { undeleted.insert(pair) }
                }
            }
        }
        for (pair, t) in plan.targets {
            // Still in one browser only. With no entry it counts as new there and is created next time;
            // with its old one it could count as deleted from the other.
            if uncreated.contains(pair) { continue }
            var parent = t.parent
            var sides: [SideInfo?] = (0...1).map { s in
                if refused[pair] == s || !t.include[s] { return nil }
                guard let id = t.nodes[s]?.id ?? stored[s][pair]?.id else { return nil }
                if let r = stored[s][pair] { return SideInfo(id: id, title: r.title ?? t.want[s].title, url: r.url ?? t.want[s].url) }
                return t.nodes[s].map { SideInfo(id: id, title: $0.title, url: $0.url) }
            }
            // Where a browser didn't follow the other, what it still has becomes the common ancestor, so the
            // other one's version counts as the change. Only there: what did reach both is settled, and must
            // not look like an edit or a move that beats a deletion made before the next run.
            for s in 0...1 {
                guard let n = t.nodes[s] else { continue }
                if unmoved[s].contains(pair) { parent = plan.pairOf[s][n.parent] ?? parent }
                if unedited[s].contains(pair) {
                    if n.title != t.want[s].title { sides[1 - s]?.title = n.title }
                    if n.url != t.want[s].url { sides[1 - s]?.url = n.url }
                }
            }
            out.entries[pair] = Entry(kind: t.kind, parent: parent, sides: sides)
        }
        for pair in undeleted { out.entries[pair] = plan.dropped[pair] }
        for s in 0...1 {
            // Where only a copy is left of something to be deleted, that is the item now.
            for (id, c) in copies[s] where undeleted.contains(c.pair) && deleted[s].remove(c.pair) != nil {
                out.entries[c.pair]!.sides[s] = SideInfo(id: id, title: c.title, url: c.url)
                out.entries[c.pair]!.parent = c.parent
                copies[s][id] = nil
            }
            copies[s] = copies[s].filter { out.entries[$1.pair] != nil }
        }
        if copies.contains(where: { !$0.isEmpty }) { out.copies = copies }
        if !uncreated.isEmpty { out.uncopied = (0...1).map { s in Set(uncreated.compactMap { plan.targets[$0]?.nodes[s]?.id ?? stored[s][$0]?.id }) } }
        return out
    }

    // MARK: - Matching

    /// What makes two items "the same" when IDs can't tell. Unused fields stay `nil`.
    private struct Key: Hashable {
        var parent: String?
        var kind: Kind
        var title: String?
        var url: String?
    }

    private static func match(base: Baseline, trees: [FlatTree], firstSync: Bool, urlKey: URLKey) -> [[String: String]] {
        var pairOf: [[String: String]] = [[:], [:]]
        for s in 0...1 {
            for r in RootRef.all { pairOf[s][r] = r }
            for (pair, e) in base.entries {
                if let i = e.sides[s], let n = trees[s].nodes[i.id], n.kind == e.kind { pairOf[s][i.id] = pair }
            }
            guard trees[s].nodes.keys.contains(where: { pairOf[s][$0] == nil }) else { continue }
            // A browser can re-download everything with new IDs. Recognise those by content so it
            // isn't mistaken for "all deleted, and all added again". Each item takes the first
            // pair with the same content in its old folder, in the old order, whose own item is gone. Or was
            // changed: what still is as it was goes on as that pair, and the changed one is new next to it.
            func look(_ parent: String?, _ n: FlatNode) -> Key { Key(parent: parent, kind: n.kind, title: n.title, url: n.url) }
            var old: [Key: ArraySlice<String>] = [:], inside: [String: [String]] = [:]
            for (pair, e) in base.entries where e.sides[s] != nil { inside[e.parent, default: []].append(pair) }
            for (p, list) in inside {
                let pos = Dictionary((base.order[p] ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                for pair in list.sorted(by: { (pos[$0] ?? .max, $0) < (pos[$1] ?? .max, $1) }) {
                    let e = base.entries[pair]!, was = e.sides[s]!
                    old[Key(parent: p, kind: e.kind, title: was.title, url: was.url), default: []].append(pair)
                }
            }
            var idOf: [String: String] = [:]
            for (id, pair) in pairOf[s] { idOf[pair] = id }
            var queue = RootRef.all, next = 0
            while next < queue.count {
                let p = queue[next]
                next += 1
                for id in trees[s].children[p] ?? [] {
                    let n = trees[s].nodes[id]!
                    if n.kind == .folder { queue.append(id) }
                    guard pairOf[s][id] == nil, let pp = pairOf[s][p] else { continue }
                    let k = look(pp, n)
                    while let pair = old[k]?.popFirst() {
                        if let own = idOf[pair] {
                            let m = trees[s].nodes[own]!
                            if m.permanent || look(pairOf[s][m.parent], m) == k { continue } // It's still there.
                            // A new folder with the old name isn't the old folder, if that still has something
                            // of what was in it and the new one doesn't.
                            func still(_ id: String) -> Bool { pairOf[s][id].flatMap { base.entries[$0]?.parent } == pair }
                            func again(_ id: String) -> Bool { old[look(pair, trees[s].nodes[id]!)] != nil }
                            if n.kind == .folder, (trees[s].children[own] ?? []).contains(where: still), !(trees[s].children[id] ?? []).contains(where: again) { continue }
                            pairOf[s][own] = nil
                        }
                        pairOf[s][id] = pair; idOf[pair] = id
                        break
                    }
                }
            }
        }

        // The same thing added in both browsers, in the same folder. Each Safari item takes the first
        // unmatched Chrome item that looks the same: first by title and URL, then by URL alone.
        func bind(_ a: String, _ b: String) { let pair = UUID().uuidString; pairOf[0][a] = pair; pairOf[1][b] = pair }
        func key(_ s: Int, _ id: String, exact: Bool) -> Key {
            let n = trees[s].nodes[id]!
            return n.kind == .folder ? Key(kind: .folder, title: n.title) : Key(kind: .bookmark, title: exact ? n.title : nil, url: urlKey(n.url))
        }
        var chromeID: [String: String] = [:]
        for (id, pair) in pairOf[1] { chromeID[pair] = id }
        // Goes through all of Safari's folders, top-down: one that Chrome has too can be inside one it doesn't.
        var queue = RootRef.all, next = 0
        while next < queue.count {
            let a = queue[next]
            next += 1
            for exact in [true, false] {
                guard let b = pairOf[0][a].flatMap({ chromeID[$0] }) else { break }
                var free: [Key: ArraySlice<String>] = [:]
                for y in trees[1].children[b] ?? [] where pairOf[1][y] == nil { free[key(1, y, exact: exact), default: []].append(y) }
                if free.isEmpty { break }
                for x in trees[0].children[a] ?? [] where pairOf[0][x] == nil {
                    guard let y = free[key(0, x, exact: exact)]?.popFirst() else { continue }
                    bind(x, y)
                    chromeID[pairOf[0][x]!] = y
                }
            }
            queue += (trees[0].children[a] ?? []).filter { trees[0].nodes[$0]!.kind == .folder }
        }

        // First run only: the same page filed in different folders is one bookmark, not two.
        if firstSync {
            let order = trees.map(walk)
            for exact in [true, false] {
                var free: [Key: ArraySlice<String>] = [:]
                for y in order[1] where pairOf[1][y] == nil && trees[1].nodes[y]!.url != nil { free[key(1, y, exact: exact), default: []].append(y) }
                for x in order[0] where pairOf[0][x] == nil && trees[0].nodes[x]!.url != nil {
                    if let y = free[key(0, x, exact: exact)]?.popFirst() { bind(x, y) }
                }
            }
        }
        return pairOf
    }

    /// Items in one folder that look the same are paired in the order they have in each browser, and bookmarks
    /// that look the same and have changed places keep their places. Any other way, two Macs may pair them
    /// differently, and move them past each other forever.
    private static func uncross(_ pairOf: inout [[String: String]], twins: [Set<String>], trees: [FlatTree], urlKey: URLKey) {
        var chromeID: [String: String] = [:]
        for (id, pair) in pairOf[1] where !twins[1].contains(id) { chromeID[pair] = id }
        let place = Dictionary(uniqueKeysWithValues: walk(trees[1]).enumerated().map { ($1, $0) })
        /// The key of a Safari item that looks the same in Chrome, and the item there.
        func key(_ id: String) -> (Key, FlatNode)? {
            guard !twins[0].contains(id), let other = pairOf[0][id].flatMap({ chromeID[$0] }), let a = trees[0].nodes[id], let b = trees[1].nodes[other],
                  !a.permanent, !b.permanent, a.title == b.title, urlKey(a.url) == urlKey(b.url) else { return nil }
            return (Key(parent: pairOf[0][a.parent], kind: a.kind, title: a.title, url: urlKey(a.url)), b)
        }
        // A level at a time, as pairing two folders differently changes what counts as the same folder further in.
        var level = RootRef.all
        while !level.isEmpty {
            level = level.flatMap { trees[0].children[$0] ?? [] }
            var alike: [Key: [String]] = [:]
            for id in level { if let (k, b) = key(id), pairOf[1][b.parent] == k.parent { alike[k, default: []].append(id) } }
            for ids in alike.values where ids.count > 1 {
                let pairs = ids.map { pairOf[0][$0]! }, others = pairs.map { chromeID[$0]! }.sorted { place[$0]! < place[$1]! }
                for (pair, other) in zip(pairs, others) { pairOf[1][other] = pair; chromeID[pair] = other }
            }
        }
        // Bookmarks that look the same, each in the folder that another of them has in Chrome, round to the first.
        var moved: [Key: [(pair: String, from: String, to: String)]] = [:]
        for id in walk(trees[0]) where trees[0].nodes[id]!.kind == .bookmark {
            guard case (var k, let b)? = key(id), let from = k.parent, let to = pairOf[1][b.parent], from != to else { continue }
            k.parent = nil
            moved[k, default: []].append((pairOf[0][id]!, from, to))
        }
        for list in moved.values where list.count > 1 {
            var left = Dictionary(grouping: list, by: \.from), path: [(pair: String, from: String, to: String)] = []
            for start in list {
                if let first = left[start.from]?.popLast() { path = [first] }
                while let last = path.last {
                    if let i = path.lastIndex(where: { $0.from == last.to }) {
                        let round = path[i...].map(\.pair), theirs = round.map { chromeID[$0]! }
                        for (n, pair) in round.enumerated() {
                            let other = theirs[(n + round.count - 1) % round.count]
                            pairOf[1][other] = pair; chromeID[pair] = other
                        }
                        path.removeSubrange(i...)
                    } else if let more = left[last.to]?.popLast() { path.append(more) } else { path.removeLast() }
                }
            }
        }
    }

    /// Second copies: items new in one browser that look exactly like one next to them. On a second Mac this
    /// app makes the same copies as here, and iCloud and Chrome Sync bring them over. Copied to the other
    /// browser they would be new to that Mac in turn, and so on without end. So a second copy isn't copied,
    /// but follows the item it looks like: edited, moved and deleted with it, or what is deleted in the other
    /// browser would come back. It's never deleted for being a copy: both Macs would, each the other's.
    ///
    /// A folder is a copy by its name alone. What is in it counts as being in the other one, and stays where it
    /// is: each Mac takes its own folder for the original, and would move things there.
    private static func findTwins(base: Baseline, trees: [FlatTree], pairOf: inout [[String: String]], urlKey: URLKey) -> [Set<String>] {
        var twins: [Set<String>] = [[], []]
        guard (0...1).contains(where: { s in trees[s].nodes.keys.contains { pairOf[s][$0] == nil } }) else { return twins }
        /// The item itself for each pair, as opposed to its copies.
        var here: [[String: String]] = [[:], [:]]
        for s in 0...1 { for (id, pair) in pairOf[s] { here[s][pair] = id } }
        // How the items that a copy could be of look in each browser.
        var known: [[Key: String]] = [[:], [:]]
        func key(_ s: Int, _ id: String) -> Key? {
            let n = trees[s].nodes[id]!
            return pairOf[s][n.parent].map { Key(parent: $0, kind: n.kind, title: n.title, url: urlKey(n.url)) }
        }
        func note(_ s: Int, _ id: String) {
            guard let pair = pairOf[s][id], let k = key(s, id) else { return }
            known[s][k, default: pair] = pair
            // Changed here, the other browser is to follow, and its copies may have done so already. But what
            // looks the way it still does there, after a change on its own side, is a new item in its place.
            let n = trees[s].nodes[id]!, was = base.entries[pair]
            if was?.parent != k.parent || was?.sides[s]?.title != n.title || was?.sides[s]?.url != n.url { known[1 - s][k, default: pair] = pair }
        }
        /// What this is a copy of since an earlier run, unless one of the two was changed here since then.
        func recorded(_ s: Int, _ id: String) -> String? {
            guard let c = base.copies?[s][id], let e = base.entries[c.pair]?.sides[s], let first = here[s][c.pair] else { return nil }
            let n = trees[s].nodes[id]!, m = trees[s].nodes[first]!
            return n.title == c.title && n.url == c.url && pairOf[s][n.parent] == c.parent && m.title == e.title && m.url == e.url
                && pairOf[s][m.parent] == base.entries[c.pair]!.parent ? c.pair : nil
        }
        func inside(_ s: Int, _ id: String, _ folder: String) -> Bool {
            var up = trees[s].nodes[id]
            while let n = up, n.id != folder { up = trees[s].nodes[n.parent] }
            return up != nil
        }
        /// The folder that is at this place in the other browser, if here it was put into this new one of the
        /// same name. Then this one is that folder, and the one in it is new.
        func around(_ s: Int, _ id: String, _ k: Key) -> String? {
            guard k.kind == .folder, let pair = known[1 - s][k], let first = here[s][pair], inside(s, first, id) else { return nil }
            return pair
        }
        func assign(_ s: Int, _ id: String) {
            let k = key(s, id)!
            if !trees[s].nodes[id]!.permanent, base.uncopied?[s].contains(id) != true, let pair = known[s][k] ?? recorded(s, id) ?? around(s, id, k) {
                pairOf[s][id] = pair
                guard let first = here[s][pair] else {
                    here[s][pair] = id // The item itself, such as one just added in both browsers.
                    return
                }
                if !inside(s, first, id) { twins[s].insert(id); return }
                // Moved into its own copy. That one is in its place now, and this one is new in there.
                here[s][pair] = id
                pairOf[s][first] = nil
            } else {
                let pair = UUID().uuidString
                pairOf[s][id] = pair
                here[s][pair] = id
                note(s, id)
            }
        }
        // Folders first, a level at a time, then what is in them: an item can be in one of the copies of its
        // folder, and must be noted before anything that looks like it is taken for new.
        let all = trees.map(walk)
        for s in 0...1 { for id in all[s] where trees[s].nodes[id]!.kind == .folder { note(s, id) } }
        for s in 0...1 {
            var level = RootRef.all
            while !level.isEmpty {
                level = level.flatMap { trees[s].children[$0] ?? [] }.filter { trees[s].nodes[$0]!.kind == .folder }
                for id in level { note(s, id) }
                for id in level where pairOf[s][id] == nil { assign(s, id) }
            }
        }
        for s in 0...1 { for id in all[s] { note(s, id) } }
        for s in 0...1 { for id in all[s] where pairOf[s][id] == nil { assign(s, id) } }
        return twins
    }

    static func walk(_ t: FlatTree) -> [String] {
        var out: [String] = []
        func go(_ p: String) { for c in t.children[p] ?? [] { out.append(c); go(c) } }
        RootRef.all.forEach(go)
        return out
    }

    // MARK: - Resolving

    private static func resolve(_ a: String?, _ b: String?, _ baseA: String?, _ baseB: String?, known: Bool, pref: Int, same: (String?, String?) -> Bool) -> (String?, String?) {
        guard let a else { return (b, b) }
        guard let b else { return (a, a) }
        if known {
            let changed = (a != baseA, b != baseB)
            if !changed.0 && !changed.1 { return (a, b) }
            if changed.0 != changed.1 { return changed.0 ? (a, a) : (b, b) }
        }
        if same(a, b) { return (a, b) }
        return pref == 0 ? (a, a) : (b, b)
    }

    /// Opposite moves (A into B here, B into A there) can form a loop. Fall back to the preferred side.
    private static func breakCycles(_ parent: inout [String: String], keep: Set<String>, nodes: [String: [FlatNode?]], pairOf: [[String: String]], pref: Int) {
        func cycle() -> [String]? {
            var safe = Set(RootRef.all)
            for start in parent.keys.sorted() {
                var path: [String] = [], seen = Set<String>(), p = start
                while !safe.contains(p) {
                    if !seen.insert(p).inserted { return Array(path[path.firstIndex(of: p)!...]) }
                    path.append(p)
                    p = parent[p] ?? RootRef.other
                }
                safe.formUnion(path)
            }
            return nil
        }
        var tried = Set<String>()
        while let loop = cycle() {
            let fresh = loop.filter { tried.insert($0).inserted }
            if fresh.isEmpty { parent[loop.min()!] = RootRef.other; continue }
            for x in fresh { if let n = nodes[x]?[pref] { parent[x] = pairOf[pref][n.parent]! } }
        }
    }

    /// The list that was reordered wins (the preferred side's if both or neither were). Items only
    /// in the other list go right after the item they follow there.
    private static func mergeOrder(_ lists: [[String]], base: [String], all: Set<String>, pref: Int) -> [String] {
        func reordered(_ l: [String]) -> Bool {
            let inBase = Set(base), inList = Set(l)
            return l.filter(inBase.contains) != base.filter(inList.contains)
        }
        let r = lists.map(reordered)
        let first = r[0] != r[1] ? (r[0] ? 0 : 1) : pref
        var have = Set(lists[first])
        var front: [String] = [], after: [String: [String]] = [:]
        var anchor: String? // The last item of `lists[first]` seen: a run of new items goes after it.
        for x in lists[1 - first] {
            if !have.insert(x).inserted { anchor = x } else if let anchor { after[anchor, default: []].append(x) } else { front.append(x) }
        }
        var out = front
        for x in lists[first] { out.append(x); out += after[x] ?? [] }
        return out + all.subtracting(have).sorted()
    }

    // MARK: - Operations

    private static func generateOps(side s: Int, tree: FlatTree, pairOf: [String: String], plan: inout MergePlan) {
        var ops: [Op] = [], owners: [String] = []
        func emit(_ op: Op, _ pair: String) { ops.append(op); owners.append(pair) }
        let doomed = walk(tree).filter { plan.targets[pairOf[$0]!] == nil }
        for id in doomed where tree.nodes[id]!.kind == .bookmark { emit(Op(verb: .delete, ref: id, kind: .bookmark), pairOf[id]!) }

        // Top-down, so every parent is already in its final place when its children are handled.
        var queue = RootRef.all.map { ($0, $0) }, next = 0
        while next < queue.count {
            let (parentPair, parentRef) = queue[next]
            next += 1
            let desired = (plan.order[parentPair] ?? []).filter { plan.targets[$0]!.nodes[s] != nil || plan.targets[$0]!.include[s] }
            let position = Dictionary(uniqueKeysWithValues: (tree.children[parentRef] ?? []).enumerated().map { ($1, $0) })
            let staying = desired.compactMap { pair in plan.targets[pair]!.nodes[s].flatMap { n in position[n.id].map { (pair, $0) } } }
            let fixed = longestIncreasing(staying)
            var prev: String?
            for pair in desired {
                let t = plan.targets[pair]!, want = t.want[s]
                if let n = t.nodes[s], n.parent != parentRef, pairOf[n.parent] == parentPair { // In this folder's second copy.
                    if n.title != want.title || n.url != want.url { emit(Op(verb: .update, ref: n.id, kind: t.kind, title: want.title, url: want.url), pair) }
                    if t.kind == .folder { queue.append((pair, n.id)) }
                    continue
                }
                let ref: String
                if let n = t.nodes[s] {
                    ref = n.id
                    if !n.permanent {
                        if !fixed.contains(pair) { emit(Op(verb: .move, ref: ref, kind: t.kind, parent: parentRef, after: prev), pair) }
                        if n.title != want.title || n.url != want.url { emit(Op(verb: .update, ref: ref, kind: t.kind, title: want.title, url: want.url), pair) }
                    }
                } else {
                    ref = "new:" + pair
                    emit(Op(verb: .create, ref: ref, kind: t.kind, parent: parentRef, after: prev, title: want.title, url: want.url), pair)
                }
                if t.kind == .folder { queue.append((pair, ref)) }
                prev = ref
            }
        }
        // Second copies go along with the item they look like, which is in place by now.
        for id in plan.twins[s].isEmpty ? [] : walk(tree) where plan.twins[s].contains(id) {
            let pair = pairOf[id]!, n = tree.nodes[id]!
            guard let t = plan.targets[pair] else { continue }
            if pairOf[n.parent] != t.parent {
                let folder = RootRef.all.contains(t.parent) ? t.parent : plan.targets[t.parent]!.nodes[s]?.id ?? "new:" + t.parent
                emit(Op(verb: .move, ref: id, kind: n.kind, parent: folder, after: t.nodes[s]?.id), pair)
            }
            let want = t.want[s]
            if n.title != want.title || normalizedURL(n.url) != normalizedURL(want.url) { emit(Op(verb: .update, ref: id, kind: n.kind, title: want.title, url: want.url), pair) }
        }
        // Deepest first. Folders are only ever removed once empty.
        for id in doomed.reversed() where tree.nodes[id]!.kind == .folder && !tree.nodes[id]!.permanent {
            emit(Op(verb: .delete, ref: id, kind: .folder), pairOf[id]!)
        }
        plan.ops[s] = ops
        plan.opPairs[s] = owners
    }

    /// The largest set of siblings already in the right relative order; only the rest need moving.
    private static func longestIncreasing(_ items: [(String, Int)]) -> Set<String> {
        var tails: [Int] = [], back = [Int](repeating: -1, count: items.count)
        for i in items.indices {
            var lo = 0, hi = tails.count
            while lo < hi { let m = (lo + hi) / 2; if items[tails[m]].1 < items[i].1 { lo = m + 1 } else { hi = m } }
            if lo > 0 { back[i] = tails[lo - 1] }
            if lo == tails.count { tails.append(i) } else { tails[lo] = i }
        }
        var out = Set<String>(), i = tails.last ?? -1
        while i >= 0 { out.insert(items[i].0); i = back[i] }
        return out
    }
}

/// `normalizedURL`, remembered: matching compares the same URLs many times, and parsing them is slow.
final class URLKey {
    private var memo: [String: String] = [:]
    func callAsFunction(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let hit = memo[raw] { return hit }
        let key = normalizedURL(raw) ?? raw
        memo[raw] = key
        return key
    }
}
