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
    var dropped: [String: Entry] = [:]

    public var isEmpty: Bool { ops[0].isEmpty && ops[1].isEmpty }
    public func deletions(on side: Side) -> Int { ops[side.rawValue].lazy.filter { $0.verb == .delete && $0.kind == .bookmark }.count }
    public func count(_ verb: Op.Verb, on side: Side) -> Int { ops[side.rawValue].lazy.filter { $0.verb == verb }.count }
}

public enum Merger {
    public static func merge(base: Baseline, safari: FlatTree, chrome: FlatTree, options: MergeOptions = .init()) -> MergePlan {
        let trees = [safari, chrome]
        let pref = options.prefer.rawValue
        var pairOf = match(base: base, trees: trees, firstSync: options.firstSync != nil)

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
                // New on one side. Dropped only if the user chose to replace this side at first sync.
                let replaced = (options.firstSync == .keepSafari && k == 1) || (options.firstSync == .keepChrome && k == 0)
                if !replaced { keep.insert(pair) }
                continue
            }
            let edited = e.sides[k].map { $0.title != n[k]!.title || $0.url != n[k]!.url } ?? true
            if e.sides[o] == nil {
                keep.insert(pair)
                include[pair]![o] = edited
            } else if options.restoreDeletions || edited {
                keep.insert(pair) // An edit beats a deletion: never lose the user's newer work.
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
        for pair in keep {
            let n = nodes[pair]!, e = base.entries[pair]
            let t = resolve(n[0]?.title, n[1]?.title, e?.sides[0]?.title, e?.sides[1]?.title, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref, same: ==)
            let u = resolve(n[0]?.url, n[1]?.url, e?.sides[0]?.url, e?.sides[1]?.url, known: e?.sides[0] != nil && e?.sides[1] != nil, pref: pref) { normalizedURL($0) == normalizedURL($1) }
            plan.targets[pair] = .init(kind: (n[0] ?? n[1])!.kind, parent: parent[pair]!, nodes: n,
                                       want: [SideInfo(id: "", title: t.0 ?? "", url: u.0), SideInfo(id: "", title: t.1 ?? "", url: u.1)],
                                       include: include[pair]!, base: e)
        }
        for (pair, e) in base.entries where nodes[pair] != nil && !keep.contains(pair) { plan.dropped[pair] = e }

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

    /// Build the next baseline from what actually happened. Anything that failed keeps its old
    /// entry, so the next run sees the same difference and tries again.
    public static func nextBaseline(plan: MergePlan, results: [[OpResult]], chromeInstance: String?) -> Baseline {
        var out = Baseline()
        out.chromeInstance = chromeInstance
        out.order = plan.order
        var failed = Set<String>()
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
                } else if op.verb == .create, op.kind == .bookmark, r.permanent == true {
                    refused[pair] = s
                } else {
                    failed.insert(pair)
                }
            }
        }
        for (pair, t) in plan.targets {
            if failed.contains(pair) { if let b = t.base { out.entries[pair] = b }; continue }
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
        for (pair, e) in plan.dropped where failed.contains(pair) { out.entries[pair] = e }
        return out
    }

    // MARK: - Matching

    private static func match(base: Baseline, trees: [FlatTree], firstSync: Bool) -> [[String: String]] {
        var pairOf: [[String: String]] = [[:], [:]]
        for s in 0...1 {
            for r in RootRef.all { pairOf[s][r] = r }
            for (pair, e) in base.entries {
                if let i = e.sides[s], let n = trees[s].nodes[i.id], n.kind == e.kind { pairOf[s][i.id] = pair }
            }
            // A browser can re-download everything with new IDs. Recognise those by content so it
            // isn't mistaken for "all deleted, and all added again".
            var bound = Set(pairOf[s].values)
            var missing: [String: [String]] = [:]
            for (pair, e) in base.entries where e.sides[s] != nil && !bound.contains(pair) { missing[e.parent, default: []].append(pair) }
            for (p, list) in missing {
                let pos = Dictionary((base.order[p] ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                missing[p] = list.sorted { (pos[$0] ?? .max, $0) < (pos[$1] ?? .max, $1) }
            }
            var queue = RootRef.all
            while !queue.isEmpty {
                let p = queue.removeFirst()
                for id in trees[s].children[p] ?? [] {
                    let n = trees[s].nodes[id]!
                    if pairOf[s][id] == nil, let pp = pairOf[s][p],
                       let hit = missing[pp]?.first(where: { !bound.contains($0) && base.entries[$0]!.kind == n.kind && base.entries[$0]!.sides[s]!.title == n.title && base.entries[$0]!.sides[s]!.url == n.url }) {
                        pairOf[s][id] = hit
                        bound.insert(hit)
                    }
                    if n.kind == .folder { queue.append(id) }
                }
            }
        }

        // The same thing added in both browsers, in the same folder.
        func bind(_ a: String, _ b: String) { let pair = UUID().uuidString; pairOf[0][a] = pair; pairOf[1][b] = pair }
        var chromeID: [String: String] = [:]
        for (id, pair) in pairOf[1] { chromeID[pair] = id }
        var queue = RootRef.all.map { ($0, $0) }
        while !queue.isEmpty {
            let (a, b) = queue.removeFirst()
            for exact in [true, false] {
                var free = (trees[1].children[b] ?? []).filter { pairOf[1][$0] == nil }
                for x in trees[0].children[a] ?? [] where pairOf[0][x] == nil {
                    let n = trees[0].nodes[x]!
                    guard let i = free.firstIndex(where: { y in
                        let m = trees[1].nodes[y]!
                        guard m.kind == n.kind else { return false }
                        if n.kind == .folder { return m.title == n.title }
                        return normalizedURL(m.url) == normalizedURL(n.url) && (!exact || m.title == n.title)
                    }) else { continue }
                    let y = free.remove(at: i)
                    bind(x, y)
                    chromeID[pairOf[0][x]!] = y
                }
            }
            for x in trees[0].children[a] ?? [] where trees[0].nodes[x]!.kind == .folder {
                if let pair = pairOf[0][x], let y = chromeID[pair], trees[1].nodes[y] != nil { queue.append((x, y)) }
            }
        }

        // First run only: the same page filed in different folders is one bookmark, not two.
        if firstSync {
            let order = trees.map(walk)
            for exact in [true, false] {
                var byURL: [String: [String]] = [:]
                for y in order[1] where pairOf[1][y] == nil { if let u = normalizedURL(trees[1].nodes[y]!.url) { byURL[u, default: []].append(y) } }
                for x in order[0] where pairOf[0][x] == nil {
                    let n = trees[0].nodes[x]!
                    guard let u = normalizedURL(n.url), let i = byURL[u]?.firstIndex(where: { !exact || trees[1].nodes[$0]!.title == n.title }) else { continue }
                    bind(x, byURL[u]!.remove(at: i))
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

    private static func mergeOrder(_ lists: [[String]], base: [String], all: Set<String>, pref: Int) -> [String] {
        func reordered(_ l: [String]) -> Bool {
            let inBase = Set(base), inList = Set(l)
            return l.filter(inBase.contains) != base.filter(inList.contains)
        }
        let r = lists.map(reordered)
        let first = r[0] != r[1] ? (r[0] ? 0 : 1) : pref
        var out = lists[first]
        var have = Set(out)
        var prev: String?
        for x in lists[1 - first] {
            if have.insert(x).inserted {
                if let prev, let i = out.firstIndex(of: prev) { out.insert(x, at: i + 1) } else { out.insert(x, at: 0) }
            }
            prev = x
        }
        return out + all.subtracting(have).sorted()
    }

    // MARK: - Operations

    private static func generateOps(side s: Int, tree: FlatTree, pairOf: [String: String], plan: inout MergePlan) {
        var ops: [Op] = [], owners: [String] = []
        func emit(_ op: Op, _ pair: String) { ops.append(op); owners.append(pair) }
        let doomed = walk(tree).filter { plan.targets[pairOf[$0]!] == nil }
        for id in doomed where tree.nodes[id]!.kind == .bookmark { emit(Op(verb: .delete, ref: id, kind: .bookmark), pairOf[id]!) }

        // Top-down, so every parent is already in its final place when its children are handled.
        var queue = RootRef.all.map { ($0, $0) }
        while !queue.isEmpty {
            let (parentPair, parentRef) = queue.removeFirst()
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
