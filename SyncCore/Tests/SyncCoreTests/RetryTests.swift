import XCTest
@testable import SyncCore

/// What the next run does after Chrome refused, dropped out of, or only half finished the last one.
final class RetryTests: XCTestCase {
    private func world(_ titles: [String] = ["A", "B", "C"]) throws -> World {
        let w = World(try Fixture.make(bar: titles.map { Fixture.leaf($0, "https://\($0.lowercased()).example/") }))
        try w.sync(.init(firstSync: .merge))
        XCTAssertEqual(w.s, w.c)
        return w
    }
    private func create(_ title: String, in parent: String, after: String? = nil) -> Op {
        Op(verb: .create, ref: "new:\(title)", kind: .bookmark, parent: parent, after: after, title: title, url: "https://\(title.lowercased()).example/")
    }
    private func titles(_ t: FlatTree, _ parent: String) -> [String] { t.children[parent]!.map { t.nodes[$0]!.title } }

    /// One run in which Chrome carries out only the first `n` operations.
    private func sync(_ w: World, chromeDoes n: Int, _ options: MergeOptions = .init()) throws {
        w.chrome.failAfter = n
        try w.sync(options)
        w.chrome.failAfter = .max
    }

    func testReorderInSafariSurvivesAFailedChromeRun() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .move, ref: w.safariID("C"), kind: .bookmark, parent: RootRef.bar)])
        try sync(w, chromeDoes: 0)
        try w.sync()
        XCTAssertEqual(titles(try w.safari.snapshot().tree, RootRef.bar), ["C", "A", "B"])
        XCTAssertEqual(w.s, w.c)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// Reordered in both, so Safari wins, but Chrome doesn't hear of it. Then Safari goes back to the order
    /// both had before. That is still the latest choice, although it's nothing new to the baseline.
    func testGoingBackToTheOldOrderAfterAFailedRunWins() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .move, ref: w.safariID("B"), kind: .bookmark, parent: RootRef.bar)])
        let c = w.chromeID("C")
        w.chrome.detach(c); w.chrome.place(c, RootRef.bar, after: nil)
        try sync(w, chromeDoes: 0)
        XCTAssertEqual(titles(try w.safari.snapshot().tree, RootRef.bar), ["B", "A", "C"])
        try w.safari.edit([Op(verb: .move, ref: w.safariID("A"), kind: .bookmark, parent: RootRef.bar)])
        try w.sync()
        XCTAssertEqual(titles(try w.safari.snapshot().tree, RootRef.bar), ["A", "B", "C"])
        XCTAssertEqual(w.s, w.c)
    }

    func testReorderInChromeMadeDuringAFailedRunWins() throws {
        let w = try world()
        try w.safari.edit([create("D", in: RootRef.bar, after: w.safariID("C"))])
        try sync(w, chromeDoes: 0)
        let c = w.chromeID("C")
        w.chrome.detach(c); w.chrome.place(c, RootRef.bar, after: nil)
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(titles(w.chrome.tree, RootRef.bar).filter { $0 != "D" }, ["C", "A", "B"])
    }

    func testMakeChromeMatchSafariSurvivesAFailedRun() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/")]))
        _ = w.chrome.apply([create("X", in: RootRef.bar), create("Y", in: RootRef.other),
                            Op(verb: .create, ref: "new:F", kind: .folder, parent: RootRef.other, title: "F"), create("Z", in: "new:F")])
        let want = w.s
        try sync(w, chromeDoes: 1, .init(firstSync: .keepSafari))
        _ = w.chrome.apply([create("Later", in: RootRef.bar)])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(w.s.filter { !$0.contains("Later") }, want, "what only Chrome had must go, not be copied to Safari")
        XCTAssertTrue(w.s.contains { $0.contains("Later") }, "something added after the choice is new, not part of it")
        XCTAssertTrue(try w.sync().isEmpty)
    }

    func testFirstSyncMergeDoesNotDuplicateAfterAFailedRun() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("Mine", "https://a.example/")]))
        _ = w.chrome.apply([Op(verb: .create, ref: "new:a", kind: .bookmark, parent: RootRef.other, title: "Theirs", url: "https://a.example/")])
        let want = w.s
        try sync(w, chromeDoes: 0, .init(firstSync: .merge))
        try w.sync()
        XCTAssertEqual(w.s, want)
        XCTAssertEqual(w.c, want)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    func testRestoreSurvivesAFailedRun() throws {
        let w = try world(["A", "B", "C", "D"]), want = w.s
        w.chrome.tree = FlatTree()
        try sync(w, chromeDoes: 2, .init(restoreDeletions: true))
        try w.sync() // An ordinary run: the user's choice to restore must still hold.
        XCTAssertEqual(w.s, want)
        XCTAssertEqual(w.c, want)
    }

    /// Chrome's Mobile Bookmarks can't be deleted, so the baseline forgets it once its copy in Safari is.
    /// What is left in it must not look moved there by the user.
    func testDeletionFromMobileBookmarksSurvivesAFailedRun() throws {
        let w = try world()
        w.chrome.tree.nodes["3"] = FlatNode(id: "3", kind: .folder, title: "Mobile Bookmarks", url: nil, parent: RootRef.other, permanent: true)
        w.chrome.tree.children["3"] = []
        w.chrome.tree.children[RootRef.other] = ["3"]
        _ = w.chrome.apply([create("M", in: "3")])
        try w.sync()
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("M"), kind: .bookmark), Op(verb: .delete, ref: w.safariID("Mobile Bookmarks"), kind: .folder)])
        try sync(w, chromeDoes: 0)
        try w.sync()
        XCTAssertFalse((w.s + w.c).contains { $0.contains("M|https") })
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// Renamed in Chrome and deleted in Safari, so it is made again in Safari. Then Chrome fails to move it.
    func testItemMadeAgainInSafariIsNotDuplicatedAfterAFailedRun() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/"), Fixture.leaf("B", "https://b.example/"), Fixture.list("Old")]))
        try w.sync(.init(firstSync: .merge))
        try w.safari.edit([Op(verb: .move, ref: w.safariID("B"), kind: .bookmark, parent: RootRef.bar), Op(verb: .delete, ref: w.safariID("Old"), kind: .folder)])
        _ = w.chrome.apply([Op(verb: .update, ref: w.chromeID("Old"), kind: .folder, title: "New"), create("C", in: RootRef.bar, after: w.chromeID("A"))])
        try sync(w, chromeDoes: 0)
        XCTAssertTrue(try w.sync().ops[0].isEmpty, "Safari already has it")
        XCTAssertEqual(titles(w.chrome.tree, RootRef.bar), ["B", "New", "A", "C"])
        XCTAssertEqual(w.s, w.c)
    }

    /// Chrome has a new ID for a bookmark (as after a Chrome Sync re-download) that was renamed in Safari.
    func testReissuedIDSurvivesAFailedRun() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .update, ref: w.safariID("B"), kind: .bookmark, title: "B2", url: "https://b.example/"), create("D", in: RootRef.other)])
        _ = w.chrome.apply([Op(verb: .delete, ref: w.chromeID("B"), kind: .bookmark), create("B", in: RootRef.bar, after: w.chromeID("A"))])
        try sync(w, chromeDoes: 0)
        // Edited again before the retry, so its content no longer tells what it was.
        _ = w.chrome.apply([Op(verb: .move, ref: w.chromeID("B"), kind: .bookmark, parent: RootRef.other)])
        try w.sync()
        XCTAssertEqual(w.s.filter { $0.contains("https://b.example/") }.count, 1)
        XCTAssertEqual(w.s, w.c)
    }

    /// Moved in Chrome and renamed in Safari. Chrome fails to rename it, but the move did reach Safari. So
    /// when it's deleted there, that isn't a move in Chrome that beats the deletion.
    func testDeletionAfterAFailedRunIsNotUndoneByAChangeThatWasSynced() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/"), Fixture.list("Dev", [Fixture.leaf("Git", "https://git.example/")])]))
        try w.sync(.init(firstSync: .merge))
        _ = w.chrome.apply([Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.bar)])
        try w.safari.edit([Op(verb: .update, ref: w.safariID("Git"), kind: .bookmark, title: "Git2", url: "https://git.example/")])
        try sync(w, chromeDoes: 0)
        XCTAssertEqual(titles(try w.safari.snapshot().tree, RootRef.bar), ["Git2", "A", "Dev"])
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("Git2"), kind: .bookmark)])
        try w.sync()
        XCTAssertEqual(w.s, ["root:bar", "  A|https://a.example/", "  Dev|folder", "root:other"])
        XCTAssertEqual(w.s, w.c)
    }

    /// A new folder from Chrome reached Safari, and only Chrome's own reordering of it failed.
    func testDeletionFromANewFolderSurvivesAFailedRun() throws {
        let w = try world(["A", "B", "C", "D"])
        _ = w.chrome.apply([Op(verb: .create, ref: "new:F", kind: .folder, parent: RootRef.bar, after: w.chromeID("A"), title: "F"), create("K", in: "new:F")])
        try w.safari.edit([Op(verb: .move, ref: w.safariID("A"), kind: .bookmark, parent: RootRef.bar, after: w.safariID("D"))])
        try sync(w, chromeDoes: 0)
        XCTAssertEqual(titles(try w.safari.snapshot().tree, RootRef.bar), ["B", "C", "D", "A", "F"])
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("K"), kind: .bookmark)])
        try w.sync()
        XCTAssertFalse((w.s + w.c).contains { $0.contains("K|https") })
        XCTAssertEqual(w.s, w.c)
    }

    /// Chrome has a new ID for a folder that was deleted in Safari, and moves it before the retry.
    func testDeletionOfAReissuedFolderSurvivesAFailedRun() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/"), Fixture.list("F")]))
        try w.sync(.init(firstSync: .merge))
        _ = w.chrome.apply([Op(verb: .delete, ref: w.chromeID("F"), kind: .folder), Op(verb: .create, ref: "new:F", kind: .folder, parent: RootRef.bar, after: w.chromeID("A"), title: "F")])
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("F"), kind: .folder)])
        try sync(w, chromeDoes: 0)
        _ = w.chrome.apply([Op(verb: .move, ref: w.chromeID("F"), kind: .folder, parent: RootRef.other)])
        try w.sync()
        XCTAssertFalse((w.s + w.c).contains { $0.contains("F|folder") })
        XCTAssertEqual(w.s, w.c)
    }

    func testRefusedEditIsNotRetriedForever() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .update, ref: w.safariID("A"), kind: .bookmark, title: "A", url: "bad:thing")])
        try w.sync()
        XCTAssertTrue(try w.sync().isEmpty, "Chrome won't ever take this URL")
        XCTAssertEqual(w.chrome.tree.nodes[w.chromeID("A")]?.url, "https://a.example/")
        XCTAssertEqual(try w.safari.snapshot().tree.nodes[w.safariID("A")]?.url, "bad:thing")
        // A later good edit still gets through.
        try w.safari.edit([Op(verb: .update, ref: w.safariID("A"), kind: .bookmark, title: "A2", url: "https://a2.example/")])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
    }

    /// A second copy that didn't get its original's new title no longer looks like it, but isn't a new bookmark.
    func testASecondCopySurvivesAFailedRun() throws {
        let w = try world()
        let copy = w.chrome.apply([create("A", in: RootRef.bar, after: w.chromeID("C"))])[0].id!
        XCTAssertTrue(try w.sync().isEmpty)
        try w.safari.edit([Op(verb: .update, ref: w.safariID("A"), kind: .bookmark, title: "A2", url: "https://a.example/")])
        try sync(w, chromeDoes: 1)
        XCTAssertEqual(titles(w.chrome.tree, RootRef.bar), ["A2", "B", "C", "A"])
        XCTAssertTrue(try w.sync().ops[0].isEmpty)
        XCTAssertEqual(titles(w.chrome.tree, RootRef.bar), ["A2", "B", "C", "A2"])

        // Nor is one that is left over from a deletion.
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("A2"), kind: .bookmark)])
        try sync(w, chromeDoes: 1)
        XCTAssertEqual(w.chrome.tree.nodes.values.filter { $0.title == "A2" }.map(\.id), [copy])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(titles(w.chrome.tree, RootRef.bar), ["B", "C"])
    }

    func testNothingAppliedMeansNothingWritten() throws {
        var f = Fixture.list("F", [Fixture.leaf("Hidden", "https://h.example/")])
        f["Children"] = [["WebBookmarkType": "WebBookmarkTypeProxy", "WebBookmarkUUID": UUID().uuidString, "Title": "Hidden"]]
        let s = try Fixture.make(bar: [f])
        let before = try s.snapshot(), id = before.tree.nodes.values.first { $0.title == "F" }!.id
        let inode = { try FileManager.default.attributesOfItem(atPath: s.url.path)[.systemFileNumber] as? Int }
        let was = try inode()
        XCTAssertFalse(try s.edit([Op(verb: .delete, ref: id, kind: .folder)])[0].ok)
        XCTAssertEqual(try inode(), was, "rewriting the file would look like a change in Safari and start another sync")
    }

    /// The app saves this baseline before it asks Chrome for anything, in case it quits half-way.
    func testQuittingWhileChromeIsWrittenLosesNothing() throws {
        let w = try world(["A", "B", "C", "D"]), want = w.s
        w.chrome.tree = FlatTree()
        let s = try w.safari.snapshot(), plan = Merger.merge(base: w.base, safari: s.tree, chrome: w.chrome.tree, options: .init(restoreDeletions: true))
        w.base = Merger.nextBaseline(plan: plan, results: [try w.safari.apply(plan.ops[0], expecting: s.fingerprint) { _ in }, []], chromeInstance: nil)
        w.chrome.failAfter = 2
        _ = w.chrome.apply(plan.ops[1]) // Chrome did this much, and nobody heard.
        w.chrome.failAfter = .max
        try w.sync()
        XCTAssertEqual(w.s, want)
        XCTAssertEqual(w.c, want)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    func testHistoryCountsOnlyWhatWasDone() throws {
        let w = try world()
        try w.safari.edit([create("D", in: RootRef.bar), create("E", in: RootRef.bar)])
        try sync(w, chromeDoes: 1)
        XCTAssertEqual(w.record?.count(.create, on: .chrome), 1)
        XCTAssertEqual(w.record?.failures, 1)
    }
}
