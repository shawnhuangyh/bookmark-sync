import XCTest
@testable import SyncCore

final class UndoTests: XCTestCase {
    /// One, Two, Dev [Git, Hub], Six in both browsers.
    private func world() throws -> World {
        let w = World(try Fixture.make(bar: [Fixture.leaf("One", "https://one.example/"), Fixture.leaf("Two", "https://two.example/"),
                                             Fixture.list("Dev", [Fixture.leaf("Git", "https://git.example/"), Fixture.leaf("Hub", "https://hub.example/")]),
                                             Fixture.leaf("Six", "https://six.example/")]))
        try w.sync(.init(firstSync: .merge))
        return w
    }
    private func create(_ title: String, in parent: String, after: String? = nil) -> Op {
        Op(verb: .create, ref: "new:\(title)", kind: .bookmark, parent: parent, after: after, title: title, url: "https://\(title.lowercased()).example/")
    }
    private func delete(_ w: World, _ titles: String...) -> [Op] {
        titles.map { t in Op(verb: .delete, ref: w.chromeID(t), kind: w.chrome.tree.nodes[w.chromeID(t)]!.kind) }
    }
    private func rows(_ r: SyncRecord, _ titles: String...) -> Set<String> {
        Set(r.rows.filter { r in titles.contains { t in r.sides.contains { $0.before?.title == t || $0.after?.title == t } } }.map(\.id))
    }
    /// Edits Chrome, syncs, and returns what that sync did.
    private func after(_ w: World, _ ops: [Op]) throws -> SyncRecord {
        XCTAssertTrue(w.chrome.apply(ops).allSatisfy(\.ok))
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        return w.record!
    }
    private func undo(_ w: World, _ r: SyncRecord, _ rows: Set<String>? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        try w.sync(.init(undo: [Undo(r, rows: rows)]))
        XCTAssertEqual(w.s, w.c, file: file, line: line)
        XCTAssertTrue(try w.sync().isEmpty, "not quiescent", file: file, line: line)
    }

    func testEveryKindOfChangeIsTakenBack() throws {
        let w = try world(), was = w.c, dev = w.chromeID("Dev")
        let r = try after(w, delete(w, "Two") + [
            create("New", in: dev),
            Op(verb: .update, ref: w.chromeID("One"), kind: .bookmark, title: "Uno", url: "https://uno.example/"),
            Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.bar),
            Op(verb: .move, ref: w.chromeID("Six"), kind: .bookmark, parent: RootRef.bar),
            Op(verb: .update, ref: dev, kind: .folder, title: "Code"),
        ])
        let now = w.c, out = Undo(r).outcome(on: w.base)
        XCTAssertEqual(out.rows, Set(r.rows.map(\.id)))
        XCTAssertEqual([out.deleted, out.restored], [1, 1])

        try w.sync(.init(undo: [Undo(r)]))
        let taken = w.record!
        XCTAssertEqual(w.s, was)
        XCTAssertEqual(w.c, was)
        XCTAssertEqual(taken.undoOf, r.id)
        XCTAssertEqual(taken.headline, "Undid 6 changes")
        XCTAssertTrue(try w.sync().isEmpty)
        XCTAssertTrue(Undo(r).outcome(on: w.base).rows.isEmpty, "there's nothing left to take back")

        try undo(w, taken)
        XCTAssertEqual(w.c, now, "undoing the undo does it again")
    }

    func testDeletedFolderComesBackWithWhatWasInIt() throws {
        let w = try world(), was = w.c
        let r = try after(w, delete(w, "Git", "Hub", "Dev"))
        try undo(w, r, rows(r, "Dev"))
        XCTAssertEqual(w.c, was)
    }

    func testOneBookmarkBringsItsFolderBack() throws {
        let w = try world()
        let r = try after(w, delete(w, "Git", "Hub", "Dev"))
        try undo(w, r, rows(r, "Hub"))
        XCTAssertEqual(w.c.filter { $0.contains("Dev") || $0.contains("Hub") || $0.contains("Git") }, ["  Dev|folder", "    Hub|https://hub.example/"])
        try undo(w, r, rows(r, "Git"))
        XCTAssertEqual(w.c.filter { $0.contains("Dev") || $0.contains("Hub") || $0.contains("Git") }, ["  Dev|folder", "    Git|https://git.example/", "    Hub|https://hub.example/"])
    }

    /// The folder went in a later sync than the bookmark.
    func testAFolderThatIsGoneIsMadeAgain() throws {
        let w = try world()
        let r = try after(w, delete(w, "Hub"))
        _ = try after(w, delete(w, "Git", "Dev"))
        try undo(w, r)
        XCTAssertEqual(w.c.filter { $0.contains("Dev") || $0.contains("Hub") || $0.contains("Git") }, ["  Dev|folder", "    Hub|https://hub.example/"])
    }

    func testNewerChangesStay() throws {
        let w = try world(), dev = w.chromeID("Dev")
        let r = try after(w, [
            create("New", in: dev), create("Other", in: dev),
            Op(verb: .update, ref: w.chromeID("One"), kind: .bookmark, title: "Uno", url: "https://uno.example/"),
            Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.bar),
        ])
        _ = try after(w, [
            Op(verb: .update, ref: w.chromeID("New"), kind: .bookmark, title: "Newer", url: "https://new.example/"),
            Op(verb: .update, ref: w.chromeID("Uno"), kind: .bookmark, title: "Eins", url: "https://uno.example/"),
            Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.other),
        ])
        XCTAssertEqual(Undo(r).outcome(on: w.base).rows, rows(r, "Uno", "Other"))
        try undo(w, r)
        XCTAssertTrue(w.c.contains("    Newer|https://new.example/"))
        XCTAssertTrue(w.c.contains("  Eins|https://one.example/"), "the title is newer, the URL isn't")
        XCTAssertFalse(w.c.contains { $0.contains("Other") })
        XCTAssertEqual(w.c.firstIndex { $0.contains("Git") }, w.c.firstIndex(of: RootRef.other)! + 1)
    }

    func testAnAddedFolderStaysIfSomethingElseIsInIt() throws {
        let w = try world()
        let r = try after(w, [Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F"), create("In", in: "new:f")])
        _ = try after(w, [create("Later", in: w.chromeID("F"))])
        let out = Undo(r).outcome(on: w.base)
        XCTAssertEqual(out.rows, rows(r, "In"))
        try undo(w, r)
        XCTAssertEqual(w.c.filter { $0.contains("F|") || $0.contains("Later") || $0.contains("In|") }, ["  F|folder", "    Later|https://later.example/"])
    }

    func testABookmarkAddedAgainByHandIsNotDoubled() throws {
        let w = try world()
        let r = try after(w, delete(w, "One"))
        _ = try after(w, [create("One", in: RootRef.bar)])
        XCTAssertTrue(Undo(r).outcome(on: w.base).rows.isEmpty)
        XCTAssertTrue(try w.sync(.init(undo: [Undo(r)])).isEmpty)
    }

    /// What the first sync added to one browser is the other one's own. What it deleted can come back.
    func testFirstSync() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("S", "https://s.example/")]))
        _ = w.chrome.apply([create("C", in: RootRef.bar)])
        try w.sync(.init(firstSync: .merge))
        XCTAssertTrue(Undo(w.record!).outcome(on: w.base).rows.isEmpty)

        let v = World(try Fixture.make(bar: [Fixture.leaf("S", "https://s.example/")]))
        _ = v.chrome.apply([Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F"), create("C", in: "new:f")])
        try v.sync(.init(firstSync: .keepSafari))
        let r = v.record!
        XCTAssertEqual(Undo(r).outcome(on: v.base).rows, rows(r, "F", "C"))
        try undo(v, r, rows(r, "C"))
        XCTAssertEqual(v.s, ["root:bar", "  F|folder", "    C|https://c.example/", "  S|https://s.example/", "root:other"])
    }

    /// A sync that put a bookmark back into one browser didn't add it: taking that back must not delete it.
    func testARestoredBookmarkIsNotDeleted() throws {
        let w = try world()
        _ = w.chrome.apply(delete(w, "One"))
        try w.sync(.init(restoreDeletions: true))
        XCTAssertEqual(w.record!.rows.count, 1)
        XCTAssertTrue(Undo(w.record!).outcome(on: w.base).rows.isEmpty)
    }

    /// Records from before there was an undo have no old places, so what comes back goes to the end.
    func testOlderRecords() throws {
        let w = try world()
        var r = try after(w, delete(w, "One") + [Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.bar)])
        for i in r.rows.indices { r.rows[i].was = nil }
        try undo(w, r)
        XCTAssertEqual(w.c, ["root:bar", "  Two|https://two.example/", "  Dev|folder", "    Hub|https://hub.example/", "    Git|https://git.example/", "  Six|https://six.example/", "  One|https://one.example/", "root:other"])
    }

    /// Chrome hides Mobile Bookmarks while it is empty, and it can't be made again.
    func testBackIntoEmptyMobileBookmarks() throws {
        let w = try world()
        w.chrome.tree.nodes["3"] = FlatNode(id: "3", kind: .folder, title: "Mobile Bookmarks", url: nil, parent: RootRef.other, permanent: true)
        w.chrome.tree.children["3"] = []; w.chrome.tree.children[RootRef.other]!.append("3")
        _ = try after(w, [create("Phone", in: "3")])
        let was = w.c
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("Phone"), kind: .bookmark), Op(verb: .delete, ref: w.safariID("Mobile Bookmarks"), kind: .folder)])
        try w.sync()
        let r = w.record!
        XCTAssertNil(w.c.first { $0.contains("Phone") })
        try undo(w, r)
        XCTAssertEqual(w.c, was)
        XCTAssertEqual(w.chrome.tree.nodes[w.chromeID("Phone")]!.parent, "3")
    }

    /// The user can ask for several while a sync is running.
    func testSeveralAtOnce() throws {
        let w = try world(), was = w.c
        let first = try after(w, delete(w, "Git", "Hub", "Dev")), second = try after(w, delete(w, "One") + [create("New", in: RootRef.bar)])
        try w.sync(.init(undo: [Undo(first, rows: rows(first, "Hub")), Undo(second), Undo(first, rows: rows(first, "Git"))]))
        XCTAssertEqual(w.s, was)
        XCTAssertEqual(w.c, was)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// It is the user's wish, so it isn't questioned like bookmarks that disappeared.
    func testDeletionsAreNotQuestioned() throws {
        let w = try world()
        let r = try after(w, (0..<30).map { create("N\($0)", in: RootRef.other) })
        _ = w.chrome.apply(delete(w, "One"))
        let plan = Merger.merge(base: w.base, safari: try w.safari.snapshot().tree, chrome: w.chrome.tree, options: .init(undo: [Undo(r)]))
        XCTAssertEqual(plan.ops[0].filter { $0.verb == .delete }.count, 31)
        XCTAssertEqual(plan.deletions(on: .safari).map(\.ref), [w.safariID("One")])
    }

    func testFuzzUndo() throws {
        for seed in fuzzSeeds {
            var g = RNG(s: UInt64(seed))
            let w = World(try Fixture.make())
            defer { try? FileManager.default.removeItem(at: w.safari.url.deletingLastPathComponent()) }
            func edit(_ side: Side, _ n: Int) throws {
                if side == .chrome { randomEdits(w.chrome.tree, &g, count: n, refusable: false) { _ = w.chrome.apply($0); return w.chrome.tree } } else {
                    try randomEdits(try w.safari.snapshot().tree, &g, count: n, refusable: false) { try w.safari.edit($0); return try w.safari.snapshot().tree }
                }
            }
            try edit(.safari, 12); try edit(.chrome, 12)
            try w.sync(.init(firstSync: .merge))
            var past: [SyncRecord] = []
            /// Of two that look the same in one folder, a deleted one doesn't come back while the other is there.
            func same(_ now: [String], _ want: [String]) -> Bool { now == want || places(want).count < want.count && places(now) == places(want) }
            for round in 0..<6 {
                let label = "seed \(seed) round \(round)", side = Side.allCases.randomElement(using: &g)!
                let was = w.s
                try edit(side, 6); try w.sync()
                guard let r = w.record, !w.twins, !r.rows.isEmpty else { continue }
                past.append(r)
                let now = w.s
                switch round % 3 {
                case 0: // Everything: exactly as it was, and back again.
                    try w.sync(.init(undo: [Undo(r)]))
                    let taken = w.record!
                    if !same(w.s, was) || w.s != w.c { return XCTFail("\(label) not undone\nwas \(was)\nnow \(now)\nSafari \(w.s)\nChrome \(w.c)") }
                    XCTAssertTrue(try w.sync().isEmpty, label)
                    try w.sync(.init(undo: [Undo(taken)]))
                    if !same(w.s, now) || w.s != w.c { return XCTFail("\(label) not done again\nwas \(was)\nnow \(now)\nSafari \(w.s)\nChrome \(w.c)") }
                case 1: // Chrome drops out half-way. The next run doesn't know of the undo, but must finish it.
                    w.chrome.failAfter = Int.random(in: 0..<5, using: &g)
                    try w.sync(.init(undo: [Undo(r)]))
                    w.chrome.failAfter = .max
                    try w.sync()
                    if !same(w.s, was) || w.s != w.c { return XCTFail("\(label) not undone after a failure\nwas \(was)\nnow \(now)\nSafari \(w.s)\nChrome \(w.c)") }
                default: // Any row of any of them, with new edits in both browsers.
                    let old = past.randomElement(using: &g)!, row = old.rows.randomElement(using: &g)!
                    try edit(.safari, 2); try edit(.chrome, 2)
                    try w.sync(.init(undo: [Undo(old, rows: [row.id])]))
                    try w.sync()
                    if w.twins { continue }
                    if w.s != w.c { return XCTFail("\(label) diverged\nSafari \(w.s)\nChrome \(w.c)") }
                }
                XCTAssertTrue(try w.sync().isEmpty, label + " not quiescent")
            }
        }
    }
}
