import Foundation

/// What one sync run did to each browser, item by item, kept so the app can show it as a
/// side-by-side diff (Safari on the left, Chrome on the right).
public struct SyncRecord: Codable, Equatable, Identifiable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public var title: String
        public var url: String?
        public init(title: String, url: String? = nil) { self.title = title; self.url = url }
    }

    /// One browser's side of a changed item.
    public struct Change: Codable, Equatable, Sendable {
        /// What this browser had before the run, and has after it. `nil` means it doesn't have the item.
        public var before: Item?
        public var after: Item?
        /// What the run did to this browser. Empty when the change was made here, in the browser itself.
        public var verbs: [Op.Verb]
        /// The folder the item was in before a move to another folder: a root (`RootRef`), then folder titles.
        public var movedFrom: [String]?
        /// The first operation that failed here.
        public var error: String?
    }

    /// Where an item was: a folder, and what came before and after it there, by pair.
    public struct Place: Codable, Equatable, Sendable {
        public var folder: String
        public var previous: String?
        public var next: String?
    }

    public struct Row: Codable, Equatable, Identifiable, Sendable {
        /// The pair UUID, as in the baseline.
        public var id: String
        public var kind: Kind
        /// The folder the row is shown in: a key into `SyncRecord.folders`.
        public var folder: String
        /// Indexed by `Side.rawValue`.
        public var sides: [Change]
        /// For an item that was moved or deleted, its old place. Not in records from before there was an undo.
        public var was: Place?
        /// An added item that isn't new: it had been deleted from this browser, but not from the other.
        public var again: Bool?
    }

    public var id: UUID
    public var date: Date
    public var firstSync: FirstSync?
    /// The record of the run that this one took back.
    public var undoOf: UUID?
    /// Everything the run changed, grouped by folder, folders in tree order.
    public var rows: [Row]
    /// Each folder's path in each browser (indexed by `Side.rawValue`): a root (`RootRef`), then folder titles.
    public var folders: [String: [[String]]]

    /// Rows on which `verb` was done. The ones that failed are in `failures`.
    public func count(_ verb: Op.Verb, on side: Side) -> Int {
        rows.lazy.filter { let c = $0.sides[side.rawValue]; return c.error == nil && c.verbs.contains(verb) }.count
    }
    public var failures: Int { rows.lazy.filter { $0.sides.contains { $0.error != nil } }.count }

    /// One line for lists, such as "Added “Swift Forums” to Chrome" or "12 changes in Safari and Chrome".
    public var headline: String {
        if firstSync != nil { return "First sync" }
        if undoOf != nil {
            let item = rows.first.flatMap { r in r.sides.lazy.compactMap { $0.after ?? $0.before }.first }
            return rows.count == 1 && item?.title.isEmpty == false ? "Undid the change to “\(item!.title)”" : "Undid \(rows.count.formatted()) \(rows.count == 1 ? "change" : "changes")"
        }
        let touched = Side.allCases.filter { s in rows.contains { !$0.sides[s.rawValue].verbs.isEmpty } }
        let changes = touched.first.map { s in rows.map { $0.sides[s.rawValue] } } ?? []
        let verbs = Set(changes.map { c in [Op.Verb.create, .delete, .update, .move].first(where: c.verbs.contains) })
        let failed = changes.lazy.filter { $0.error != nil }.count
        guard touched.count == 1, verbs.count == 1, let verb = verbs.first ?? nil, failed == 0 || failed == rows.count else {
            return "\(rows.count.formatted()) \(rows.count == 1 ? "change" : "changes") in \(touched.map(\.name).joined(separator: " and "))"
        }
        let kinds = Set(rows.map(\.kind)), noun = kinds.count > 1 ? "item" : kinds.first == .folder ? "folder" : "bookmark"
        // A refused create leaves nothing on its own side, so look at both.
        let title = rows.count == 1 ? ([touched[0], touched[0].other].lazy.compactMap { rows[0].sides[$0.rawValue].after ?? rows[0].sides[$0.rawValue].before }.first?.title ?? "") : ""
        let what = title.isEmpty ? "\(rows.count.formatted()) \(noun)\(rows.count == 1 ? "" : "s")" : "“\(title)”"
        let (done, infinitive, preposition) = switch verb {
        case .create: ("Added", "add", "to")
        case .delete: ("Deleted", "delete", "from")
        case .update: ("Edited", "edit", "in")
        case .move: changes.allSatisfy { $0.movedFrom == nil } && failed == 0 ? ("Reordered", "reorder", "in") : ("Moved", "move", "in")
        }
        return "\(failed > 0 ? "Couldn't \(infinitive)" : done) \(what) \(preposition) \(touched[0].name)"
    }

    /// Describes a run from its plan, the trees the plan was made from, and what each browser reported.
    public init(plan: MergePlan, safari: FlatTree, chrome: FlatTree, results: [[OpResult]], firstSync: FirstSync? = nil, id: UUID = UUID(), date: Date = Date()) {
        self.id = id
        self.date = date
        self.firstSync = firstSync
        undoOf = plan.undid
        let trees = [safari, chrome]
        var idOf: [[String: String]] = [[:], [:]]
        for s in 0...1 { for (id, pair) in plan.pairOf[s] where !plan.twins[s].contains(id) { idOf[s][pair] = id } }
        func node(_ pair: String, _ s: Int) -> FlatNode? { idOf[s][pair].flatMap { trees[s].nodes[$0] } }
        func parentPair(_ n: FlatNode, _ s: Int) -> String { plan.pairOf[s][n.parent] ?? n.parent }

        // A folder's path in browser `s`: where it ends up, or where it was if it was deleted.
        var paths: [[String: [String]]] = [[:], [:]]
        func path(_ folder: String, _ s: Int) -> [String] {
            if RootRef.all.contains(folder) { return [folder] }
            if let p = paths[s][folder] { return p }
            var p = [RootRef.other]
            if let t = plan.targets[folder] {
                p = path(t.parent, s) + [t.want[s].title]
            } else if let k = [s, 1 - s].first(where: { node(folder, $0) != nil }), let n = node(folder, k) {
                p = path(parentPair(n, k), s) + [n.title]
            }
            paths[s][folder] = p
            return p
        }
        func oldPath(_ n: FlatNode, _ s: Int) -> [String] {
            var titles: [String] = [], p = n.parent
            while let up = trees[s].nodes[p] { titles.insert(up.title, at: 0); p = up.parent }
            return [p] + titles
        }

        // Where what is deleted or moved was, in the browser that still has it there.
        var places: [String: Place] = [:]
        for s in 0...1 {
            var previous: [String: String] = [:], following: [String: String] = [:], seen = Set<String>()
            for (op, pair) in zip(plan.ops[s], plan.opPairs[s]) where op.verb == .delete || op.verb == .move {
                guard places[pair] == nil, !plan.twins[s].contains(op.ref), let n = trees[s].nodes[op.ref] else { continue }
                if seen.insert(n.parent).inserted {
                    // An empty browser-owned folder is in no baseline, and a different pair in the next run.
                    let kids = trees[s].children[n.parent]!.filter { !plan.twins[s].contains($0) && !(trees[s].nodes[$0]!.permanent && plan.targets[plan.pairOf[s][$0]!] == nil) }
                    for (a, b) in zip(kids, kids.dropFirst()) { following[a] = plan.pairOf[s][b]; previous[b] = plan.pairOf[s][a] }
                }
                places[pair] = Place(folder: parentPair(n, s), previous: previous[op.ref], next: following[op.ref])
            }
        }

        // Every op, folded into one row per pair.
        var changes: [String: [Change]] = [:]
        for s in 0...1 {
            for (i, op) in plan.ops[s].enumerated() {
                let pair = plan.opPairs[s][i]
                let r = i < results[s].count ? results[s][i] : .failed("Not attempted")
                var sides = changes[pair] ?? (0...1).map { k in
                    let before = node(pair, k).map { Item(title: $0.title, url: $0.url) }
                    return Change(before: before, after: before, verbs: [])
                }
                if !sides[s].verbs.contains(op.verb) { sides[s].verbs.append(op.verb) } // Again for a second copy.
                if !r.ok {
                    sides[s].error = sides[s].error ?? r.error ?? "Failed"
                } else {
                    switch op.verb {
                    case .create, .update: sides[s].after = Item(title: r.title ?? op.title ?? "", url: r.url ?? op.url)
                    case .delete: sides[s].after = nil
                    case .move:
                        if let n = node(pair, s), let to = plan.targets[pair]?.parent, parentPair(n, s) != to { sides[s].movedFrom = oldPath(n, s) }
                    }
                }
                changes[pair] = sides
            }
        }

        // Tree order: the merged tree, with each deleted item put back right after the nearest earlier
        // sibling still in that folder (or first). Each folder's items are a linked list, so putting
        // thousands back stays cheap.
        var head: [String: String] = [:], next: [String: String] = [:], back = Set<String>()
        for (p, list) in plan.order {
            head[p] = list.first
            for (a, b) in zip(list, list.dropFirst()) { next[a] = b }
        }
        for s in 0...1 {
            for (folder, siblings) in trees[s].children where !plan.twins[s].contains(folder) {
                let p = plan.pairOf[s][folder] ?? folder
                var last: String?
                for id in siblings {
                    guard let pair = plan.pairOf[s][id], !plan.twins[s].contains(id) else { continue }
                    if let t = plan.targets[pair] {
                        if t.parent == p { last = pair }
                    } else if !back.insert(pair).inserted {
                        last = pair // Deleted from both browsers, by an undo, and put back for the first.
                    } else {
                        if let last { next[pair] = next[last]; next[last] = pair } else { next[pair] = head[p]; head[p] = pair }
                        last = pair
                    }
                }
            }
        }
        var rank: [String: Int] = [:]
        func visit(_ p: String) {
            var c = head[p]
            while let x = c {
                if rank[x] == nil { rank[x] = rank.count; visit(x) }
                c = next[x]
            }
        }
        for r in RootRef.all { rank[r] = rank.count; visit(r) }

        let rows = changes.map { pair, sides in
            let k = node(pair, 0) != nil ? 0 : 1
            let folder = plan.targets[pair]?.parent ?? node(pair, k).map { parentPair($0, k) } ?? RootRef.other
            return Row(id: pair, kind: plan.targets[pair]?.kind ?? node(pair, k)?.kind ?? .bookmark, folder: folder, sides: sides, was: places[pair],
                       again: plan.targets[pair]?.known == true && sides.contains { $0.verbs.contains(.create) } ? true : nil)
        }
        .sorted { a, b in
            let x = (rank[a.folder] ?? .max, rank[a.id] ?? .max), y = (rank[b.folder] ?? .max, rank[b.id] ?? .max)
            return x != y ? x < y : a.id < b.id
        }
        self.rows = rows
        folders = Dictionary(uniqueKeysWithValues: Set(rows.map(\.folder)).map { f in (f, [path(f, 0), path(f, 1)]) })
    }
}
