import Foundation

public enum FirstSync: String, Codable, CaseIterable, Sendable { case merge, keepSafari, keepChrome }

public struct MergeOptions: Sendable {
    /// Wins when both browsers changed the same thing differently.
    public var prefer: Side = .safari
    /// Set only for the very first run, when there is no baseline.
    public var firstSync: FirstSync?
    /// Recreate things missing from one browser instead of deleting them from the other.
    public var restoreDeletions = false
    public init(prefer: Side = .safari, firstSync: FirstSync? = nil, restoreDeletions: Bool = false) {
        self.prefer = prefer; self.firstSync = firstSync; self.restoreDeletions = restoreDeletions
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
        var base: Entry?
    }
    public internal(set) var ops: [[Op]] = [[], []]
    /// For each op, the pair it belongs to.
    var opPairs: [[String]] = [[], []]
    /// Each browser's IDs, mapped to pairs.
    var pairOf: [[String: String]] = [[:], [:]]
    var targets: [String: Target] = [:]
    var order: [String: [String]] = [:]
    /// The baseline's order, for folders whose reordering fails.
    var baseOrder: [String: [String]] = [:]
    /// Pairs being deleted, with the baseline entry to keep if that fails.
    var dropped: [String: Entry] = [:]

    public var isEmpty: Bool { ops[0].isEmpty && ops[1].isEmpty }
    public func deletions(on side: Side) -> Int { ops[side.rawValue].lazy.filter { $0.verb == .delete && $0.kind == .bookmark }.count }
    public func count(_ verb: Op.Verb, on side: Side) -> Int { ops[side.rawValue].lazy.filter { $0.verb == verb }.count }
}

public enum Merger {
    public static func merge(base: Baseline, safari: FlatTree, chrome: FlatTree, options: MergeOptions = .init()) -> MergePlan {
        let trees = [safari, chrome]
        let pref = options.prefer.rawValue
        let urlKey = URLKey()
        var pairOf = match(base: base, trees: trees, firstSync: options.firstSync != nil, urlKey: urlKey)

        // Whatever is still unmatched exists in one browser only.
        for s in 0...1 { for id in trees[s].nodes.keys where pairOf[s][id] == nil { pairOf[s][id] = UUID().uuidString } }

        var nodes: [String: [FlatNode?]] = [:]
        for s in 0...1 { for (id, n) in trees[s].nodes { nodes[pairOf[s][id]!, default: [nil, nil]][s] = n } }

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
        plan.baseOrder = base.order
        for pair in keep {
            let n = nodes[pair]!, e = base.entries[pair]
            let t = resolve(n[0]?.title, n[1]?.title, e?.sides[0]?.title, e?.sides[1]?.title, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref, same: ==)
            let u = resolve(n[0]?.url, n[1]?.url, e?.sides[0]?.url, e?.sides[1]?.url, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref) { urlKey($0) == urlKey($1) }
            plan.targets[pair] = .init(kind: (n[0] ?? n[1])!.kind, parent: parent[pair]!, nodes: n,
                                       want: [SideInfo(id: "", title: t.0 ?? "", url: u.0), SideInfo(id: "", title: t.1 ?? "", url: u.1)],
                                       include: include[pair]!, base: e)
        }
        for (pair, n) in nodes where !keep.contains(pair) {
            // Without an entry, this is something the user's first sync replaces. If deleting it fails, it
            // must look deleted from the other browser next time, not newly added to this one.
            let left = (n[0] ?? n[1])!
            plan.dropped[pair] = base.entries[pair] ?? Entry(kind: left.kind, parent: parent[pair]!, sides: n.map { SideInfo(id: $0?.id ?? "", title: left.title, url: left.url) })
        }

        // 3. Sibling order.
        var members: [String: Set<String>] = [:]
        for pair in keep { members[parent[pair]!, default: []].insert(pair) }
        var idOf: [[String: String]] = [[:], [:]]
        for s in 0...1 { for (id, pair) in pairOf[s] { idOf[s][pair] = id } }
        for (p, set) in members {
            let lists = (0...1).map { s in (idOf[s][p].flatMap { trees[s].children[$0] } ?? []).map { pairOf[s][$0]! }.filter(set.contains) }
            plan.order[p] = mergeOrder(lists, base: base.order[p] ?? [], all: set, pref: pref)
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
        var failed: [String: Int] = [:] // The side it failed on.
        var uncreated = Set<String>()
        var refused: [String: Int] = [:]
        var created: [[String: OpResult]] = [[:], [:]]
        var updated: [[String: OpResult]] = [[:], [:]]
        for s in 0...1 {
            for (i, op) in plan.ops[s].enumerated() {
                let pair = plan.opPairs[s][i]
                let r = i < results[s].count ? results[s][i] : .failed("not attempted")
                if r.ok {
                    if op.verb == .create { created[s][pair] = r }
                    if op.verb == .update { updated[s][pair] = r }
                } else if op.verb == .create {
                    if op.kind == .bookmark, r.permanent == true { refused[pair] = s } else { uncreated.insert(pair) }
                } else if op.verb == .update, r.permanent == true {
                    // This browser will never take the edit. Each side is recorded as it is, so they stay
                    // different without a retry on every run.
                } else {
                    failed[pair] = s
                    // Had the new order been recorded, the browser that still has the old one would look
                    // like the one that was just reordered, and win.
                    if op.verb == .move, let t = plan.targets[pair], let n = t.nodes[s], plan.pairOf[s][n.parent] == t.parent { out.order[t.parent] = plan.baseOrder[t.parent] }
                }
            }
        }
        for (pair, t) in plan.targets {
            // Still in one browser only. With no entry it counts as new there and is created next time;
            // with its old one it could count as deleted from the other.
            if uncreated.contains(pair) { continue }
            if let s = failed[pair] {
                if var b = t.base {
                    // With the IDs of now. Those of then are gone if the item was matched by its content, or was
                    // deleted in the other browser and has just been made again: the next run would add a copy.
                    for x in 0...1 { if let n = t.nodes[x] { b.sides[x]?.id = n.id } }
                    if let r = created[1 - s][pair], let id = r.id {
                        b.sides[1 - s] = SideInfo(id: id, title: r.title ?? t.want[1 - s].title, url: r.url ?? t.want[1 - s].url)
                    }
                    out.entries[pair] = b
                } else if let n = t.nodes[s], let o = t.nodes[1 - s] {
                    // Matched for the first time in this run. What the failing browser still has becomes the
                    // common ancestor, so the other one's version counts as the change.
                    let ids = s == 0 ? [n.id, o.id] : [o.id, n.id]
                    out.entries[pair] = Entry(kind: t.kind, parent: plan.pairOf[s][n.parent] ?? t.parent, sides: ids.map { SideInfo(id: $0, title: n.title, url: n.url) })
                }
                continue
            }
            let sides: [SideInfo?] = (0...1).map { s in
                if refused[pair] == s || !t.include[s] { return nil }
                if let r = created[s][pair], let id = r.id {
                    return SideInfo(id: id, title: r.title ?? t.want[s].title, url: r.url ?? t.want[s].url)
                }
                guard let n = t.nodes[s] else { return nil }
                if let r = updated[s][pair] { return SideInfo(id: n.id, title: r.title ?? t.want[s].title, url: r.url ?? t.want[s].url) }
                return SideInfo(id: n.id, title: n.title, url: n.url)
            }
            out.entries[pair] = Entry(kind: t.kind, parent: t.parent, sides: sides)
        }
        for (pair, e) in plan.dropped where failed[pair] != nil { out.entries[pair] = e }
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
            // A browser can re-download everything with new IDs. Recognise those by content so it
            // isn't mistaken for "all deleted, and all added again". Each item takes the first unbound
            // pair with the same content in its old folder, in the old order.
            let bound = Set(pairOf[s].values)
            var missing: [String: [String]] = [:]
            for (pair, e) in base.entries where e.sides[s] != nil && !bound.contains(pair) { missing[e.parent, default: []].append(pair) }
            var unclaimed: [Key: ArraySlice<String>] = [:]
            for (p, list) in missing {
                let pos = Dictionary((base.order[p] ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                for pair in list.sorted(by: { (pos[$0] ?? .max, $0) < (pos[$1] ?? .max, $1) }) {
                    let e = base.entries[pair]!, was = e.sides[s]!
                    unclaimed[Key(parent: p, kind: e.kind, title: was.title, url: was.url), default: []].append(pair)
                }
            }
            guard !unclaimed.isEmpty else { continue }
            var queue = RootRef.all, next = 0
            while next < queue.count {
                let p = queue[next]
                next += 1
                for id in trees[s].children[p] ?? [] {
                    let n = trees[s].nodes[id]!
                    if pairOf[s][id] == nil, let pp = pairOf[s][p], let hit = unclaimed[Key(parent: pp, kind: n.kind, title: n.title, url: n.url)]?.popFirst() {
                        pairOf[s][id] = hit
                    }
                    if n.kind == .folder { queue.append(id) }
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
private final class URLKey {
    private var memo: [String: String] = [:]
    func callAsFunction(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let hit = memo[raw] { return hit }
        let key = normalizedURL(raw) ?? raw
        memo[raw] = key
        return key
    }
}
