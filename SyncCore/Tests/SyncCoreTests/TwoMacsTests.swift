import XCTest
@testable import SyncCore

/// iCloud or Chrome Sync: one library, copied to each Mac's browser under IDs of its own.
private final class Cloud {
    var tree = FlatTree()

    /// Sends what `browser` changed since the last time, then makes it the same as everyone else's.
    func exchange(_ browser: Browser) {
        let new = SyncCore.Merger.walk(browser.chrome.tree)
        for id in new where browser.shared[id] == nil { browser.shared[id] = UUID().uuidString }
        func shared(_ id: String) -> String { browser.shared[id] ?? id }
        let was = browser.seen
        var now = FlatTree()
        for (id, n) in browser.chrome.tree.nodes { var m = n; m.id = shared(id); m.parent = shared(n.parent); now.nodes[m.id] = m }
        for (id, kids) in browser.chrome.tree.children { now.children[shared(id)] = kids.map(shared) }

        for id in new.map(shared) {
            let n = now.nodes[id]!, old = was.nodes[id]
            if old == nil || tree.nodes[id] == nil && old != n { put(n, now) } else if tree.nodes[id] != nil {
                if old!.title != n.title { tree.nodes[id]!.title = n.title }
                if old!.url != n.url { tree.nodes[id]!.url = n.url }
                if old!.parent != n.parent { detach(id); put(tree.nodes[id]!, now, parent: n.parent) }
            }
        }
        for id in SyncCore.Merger.walk(was).reversed() where now.nodes[id] == nil && tree.nodes[id] != nil && (tree.children[id] ?? []).isEmpty {
            detach(id); tree.nodes[id] = nil; tree.children[id] = nil
        }

        // A folder sorted here is sorted everywhere. What this browser doesn't know yet stays where it is.
        for (folder, kids) in now.children {
            guard let all = tree.children[folder] else { continue }
            let old = was.children[folder] ?? [], mine = kids.filter(all.contains)
            if mine.filter(old.contains) == old.filter(mine.contains) { continue }
            var sorted = mine[...]
            tree.children[folder] = all.map { mine.contains($0) ? sorted.removeFirst() : $0 }
        }

        var mine: [String: String] = [:]
        for (id, s) in browser.shared { mine[s] = id }
        func local(_ s: String) -> String {
            if RootRef.all.contains(s) { return s }
            if let id = mine[s] { return id }
            let id = browser.chrome.id()
            mine[s] = id; browser.shared[id] = s
            return id
        }
        var out = FlatTree()
        for (s, n) in tree.nodes { var m = n; m.id = local(s); m.parent = local(n.parent); out.nodes[m.id] = m }
        for (s, kids) in tree.children { out.children[local(s)] = kids.map(local) }
        browser.chrome.tree = out
        browser.seen = tree
    }

    private func detach(_ id: String) { tree.children[tree.nodes[id]!.parent]!.removeAll { $0 == id } }
    private func put(_ n: FlatNode, _ from: FlatTree, parent: String? = nil) {
        var n = n
        n.parent = parent ?? n.parent
        var up = n.parent
        while let x = tree.nodes[up], up != n.id { up = x.parent }
        if tree.children[n.parent] == nil || up == n.id { n.parent = RootRef.other } // Its folder is gone, or inside it.
        tree.nodes[n.id] = n
        if n.kind == .folder, tree.children[n.id] == nil { tree.children[n.id] = [] }
        let before = (from.children[n.parent] ?? []).prefix { $0 != n.id }.last { tree.children[n.parent]!.contains($0) }
        let at = before.map { tree.children[n.parent]!.firstIndex(of: $0)! + 1 } ?? 0
        tree.children[n.parent]!.insert(n.id, at: at)
    }
}

private final class Browser {
    let chrome = FakeChrome()
    var shared: [String: String] = [:], seen = FlatTree()
}

/// A Mac with both browsers and this app.
private final class Mac {
    let browsers = [Browser(), Browser()]
    var base = Baseline()
    var record: SyncRecord?
    @discardableResult func sync(undo: [Undo] = []) -> Bool {
        let trees = browsers.map(\.chrome.tree)
        let plan = Merger.merge(base: base, safari: trees[0], chrome: trees[1], options: .init(firstSync: base.isEmpty ? .merge : nil, undo: undo))
        let results = (0...1).map { browsers[$0].chrome.apply(plan.ops[$0]) }
        XCTAssertTrue(results.joined().allSatisfy(\.ok), "refused: \(results.joined().compactMap(\.error))")
        let record = SyncRecord(plan: plan, safari: trees[0], chrome: trees[1], results: results)
        XCTAssertEqual(Set(record.rows.map(\.id)), Set(plan.opPairs.joined()))
        self.record = record
        base = Merger.nextBaseline(plan: plan, results: results, chromeInstance: nil)
        return plan.isEmpty
    }
}

/// Both Macs run the app, on the same iCloud and Chrome accounts. Each copies a new bookmark to the other
/// browser, and gets the other one's copy from the cloud.
final class TwoMacsTests: XCTestCase {
    private var macs: [Mac] = [], clouds: [Cloud] = [], timing = RNG(s: 0)

    private func start(_ titles: [String] = ["a", "b"]) {
        macs = [Mac(), Mac()]
        clouds = [Cloud(), Cloud()]
        timing = RNG(s: 0)
        for t in titles { add(t, on: .chrome) }
        carry()
        macs[0].sync(); carry(); macs[1].sync(); carry()
    }
    private func add(_ title: String, on side: Side, kind: Kind = .bookmark, in parent: String = RootRef.bar, mac: Int = 0) {
        _ = edit(side, Op(verb: .create, ref: "new:x", kind: kind, parent: parent, title: title, url: kind == .bookmark ? "https://\(title).example/" : nil), mac: mac)
    }
    private func edit(_ side: Side, _ op: Op, mac: Int = 0) -> OpResult { macs[mac].browsers[side.rawValue].chrome.apply([op])[0] }
    private func tree(_ side: Side, mac: Int = 0) -> FlatTree { macs[mac].browsers[side.rawValue].chrome.tree }
    private func ids(_ title: String, _ side: Side, mac: Int = 0) -> [String] { Merger.walk(tree(side, mac: mac)).filter { tree(side, mac: mac).nodes[$0]!.title == title } }
    private func carry(_ side: Side? = nil) { for s in Side.allCases where side == nil || side == s { for _ in 0..<2 { for m in macs { clouds[s.rawValue].exchange(m.browsers[s.rawValue]) } } } }

    /// Until nothing is left to do. At first both Macs sync before the clouds have carried what the other one
    /// did. That way two changes can chase each other through the clouds forever, so after a few runs the app
    /// takes breaks (`SyncController.takeBreak`), and mostly the clouds are done when the next Mac syncs.
    @discardableResult private func settled() -> Bool {
        carry()
        for turn in 0..<60 {
            let quiet = macs.shuffled(using: &timing).map { mac in
                defer { if turn > 3, Int.random(in: 0..<10, using: &timing) < 6 { carry() } }
                return mac.sync()
            }
            carry()
            if quiet == [true, true] { return true }
            if tree(.safari).bookmarkCount > 200 { return false }
        }
        return false
    }
    private func settle(_ label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if !settled() { XCTFail("\(label) never settled: \(tree(.safari).bookmarkCount) and \(tree(.chrome).bookmarkCount) bookmarks", file: file, line: line) }
    }
    /// The clouds and the app, in any order.
    private func muddle(_ steps: Int, _ g: inout RNG) {
        for _ in 0..<steps {
            let m = Int.random(in: 0...1, using: &g)
            if Bool.random(using: &g) { macs[m].sync() } else { let s = Int.random(in: 0...1, using: &g); clouds[s].exchange(macs[m].browsers[s]) }
        }
    }
    /// What there is and where, however often.
    private func places(_ side: Side) -> Set<String> {
        let t = tree(side)
        return Set(t.nodes.values.map { n in
            var path = [n.title + "|" + (n.url ?? "folder")], p = n.parent
            while let up = t.nodes[p] { path.insert(up.title, at: 0); p = up.parent }
            return ([p] + path).joined(separator: "/")
        })
    }

    func testABookmarkIsNotCopiedBackAndForthForever() {
        for side in Side.allCases {
            start()
            add("new", on: side)
            settle()
            XCTAssertEqual(ids("new", side).count, 1)
            XCTAssertLessThanOrEqual(ids("new", side.other).count, 2)
            XCTAssertEqual(places(.safari), places(.chrome))
        }
    }

    func testAFolderIsNotCopiedBackAndForthForever() {
        for side in Side.allCases {
            start()
            let folder = edit(side, Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F")).id!
            add("x", on: side, in: folder); add("y", on: side, in: folder)
            settle()
            XCTAssertEqual(ids("F", side).count, 1)
            XCTAssertLessThanOrEqual(ids("x", side.other).count, 2)
            XCTAssertEqual(places(.safari), places(.chrome))
        }
    }

    func testTheOtherMacsCopyFollowsTheOriginal() {
        start()
        let folder = edit(.chrome, Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.other, title: "F")).id!
        settle()
        add("new", on: .chrome)
        settle()
        XCTAssertEqual(ids("new", .safari).count, 2)

        _ = edit(.chrome, Op(verb: .update, ref: ids("new", .chrome)[0], kind: .bookmark, title: "newer", url: "https://newer.example/"))
        settle()
        XCTAssertEqual([ids("new", .safari).count, ids("newer", .safari).count, ids("newer", .chrome).count], [0, 2, 1])

        _ = edit(.chrome, Op(verb: .move, ref: ids("newer", .chrome)[0], kind: .bookmark, parent: folder))
        settle()
        XCTAssertEqual(places(.safari), places(.chrome))
        XCTAssertEqual(ids("newer", .chrome).count, 1)

        _ = edit(.chrome, Op(verb: .delete, ref: ids("newer", .chrome)[0], kind: .bookmark))
        settle()
        XCTAssertEqual([ids("newer", .safari).count, ids("newer", .chrome).count], [0, 0], "a deleted bookmark came back")
    }

    /// Whichever of the two the user removes, the bookmark stays in both browsers.
    func testRemovingOneCopyByHandKeepsTheBookmark() {
        for which in 0...1 {
            start()
            add("new", on: .chrome)
            settle()
            _ = edit(.safari, Op(verb: .delete, ref: ids("new", .safari)[which], kind: .bookmark))
            settle()
            XCTAssertEqual([ids("new", .safari).count, ids("new", .chrome).count], [1, 1])
            _ = edit(.safari, Op(verb: .delete, ref: ids("new", .safari)[0], kind: .bookmark))
            settle()
            XCTAssertEqual([ids("new", .safari).count, ids("new", .chrome).count], [0, 0])
        }
    }

    /// Tidying up two folders of the same name by putting one into the other.
    func testAFolderMovedIntoItsCopy() {
        for which in 0...1 {
            start()
            let folder = edit(.chrome, Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F")).id!
            add("x", on: .chrome, in: folder)
            settle()
            let both = ids("F", .safari)
            XCTAssertEqual(both.count, 2)
            _ = edit(.safari, Op(verb: .move, ref: both[which], kind: .folder, parent: both[1 - which]))
            settle()
            XCTAssertEqual(places(.safari), places(.chrome))
            XCTAssertLessThanOrEqual(tree(.safari).bookmarkCount, 8)
        }
    }

    /// Taking a sync back on one Mac reaches the other as edits by a user, which it must not answer.
    func testUndoOnOneMac() {
        start(["a", "b", "c"])
        func all() -> [[String]] { (0...1).flatMap { m in Side.allCases.map { s in tree(s, mac: m).children[RootRef.bar]!.map { tree(s, mac: m).nodes[$0]!.title } } } }
        let was = all()
        XCTAssertEqual(was, Array(repeating: ["c", "b", "a"], count: 4))
        XCTAssertTrue(edit(.chrome, Op(verb: .delete, ref: ids("b", .chrome)[0], kind: .bookmark)).ok)
        macs[0].sync()
        let deleted = macs[0].record!
        settle()
        XCTAssertEqual(all(), Array(repeating: ["c", "a"], count: 4))
        macs[0].sync(undo: [Undo(deleted)])
        settle()
        XCTAssertEqual(all(), was)

        add("d", on: .safari)
        macs[0].sync()
        let added = macs[0].record!
        settle()
        XCTAssertEqual(all().map(\.count), [4, 4, 4, 4])
        macs[0].sync(undo: [Undo(added)])
        settle()
        XCTAssertEqual(all(), was)
    }

    /// Random edits on both Macs. In the end nothing may be left to do, both browsers must have the same
    /// bookmarks in the same folders, and not a growing pile. Half of the seeds make one edit at a time. The
    /// others make several at once, with the clouds and the app running in any order. About 1 in 500 of those,
    /// and 1 in 3000 of the first, goes on moving the same few things forever, such as two folders of the
    /// same name, each into the other. That is let through, but nothing may be lost or multiply.
    func testFuzzTwoMacs() throws {
        var restless: [Int] = []
        for seed in fuzzSeeds {
            var g = RNG(s: UInt64(seed))
            start(["a", "b", "c", "d"])
            let calm = seed % 2 == 0 // One edit at a time, as in real life.
            for round in 0..<(calm ? 15 : 6) {
                for _ in 0..<(calm ? 1 : Int.random(in: 1...4, using: &g)) { edit(&g) }
                if !calm { muddle(Int.random(in: 0...6, using: &g), &g) }
                if round % 2 == 1 || calm {
                    let label = "seed \(seed) round \(round)", done = settled()
                    XCTAssertLessThan(tree(.safari).bookmarkCount, 60, label)
                    if !done { restless.append(seed); break }
                    XCTAssertEqual(places(.safari), places(.chrome), label)
                }
            }
        }
        XCTAssertLessThanOrEqual(restless.count, 1 + fuzzSeeds.count / 100, "never settled: seeds \(restless)")
    }

    private func edit(_ g: inout RNG) {
        let side = Side.allCases.randomElement(using: &g)!, mac = Int.random(in: 0...1, using: &g), t = tree(side, mac: mac)
        let ids = t.nodes.keys.sorted(), folders = RootRef.all + ids.filter { t.nodes[$0]!.kind == .folder }
        let parent = folders.randomElement(using: &g)!, n = Int.random(in: 0..<30, using: &g), pick = ids.randomElement(using: &g)
        switch Int.random(in: 0..<10, using: &g) {
        case 0..<4: add("n\(n)", on: side, in: parent, mac: mac)
        case 4: add("f\(n % 4)", on: side, kind: .folder, in: parent, mac: mac)
        case 5, 6:
            guard let x = pick else { return }
            let k = t.nodes[x]!.kind
            _ = edit(side, Op(verb: .update, ref: x, kind: k, title: "e\(n)", url: k == .folder ? nil : "https://e\(n).example/"), mac: mac)
        case 7:
            guard let x = pick else { return }
            var up = parent
            while let m = t.nodes[up], up != x { up = m.parent }
            if up != x { _ = edit(side, Op(verb: .move, ref: x, kind: t.nodes[x]!.kind, parent: parent), mac: mac) }
        default:
            guard let x = pick else { return }
            func inside(_ id: String) -> [String] { (t.children[id] ?? []).flatMap(inside) + [id] }
            for id in inside(x) { _ = edit(side, Op(verb: .delete, ref: id, kind: t.nodes[id]!.kind), mac: mac) }
        }
    }
}
