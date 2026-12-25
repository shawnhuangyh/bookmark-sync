import XCTest
@testable import SyncCore

final class SyncTests: XCTestCase {
    func world() throws -> World {
        let w = World(try Fixture.make(bar: [Fixture.leaf("One", "https://one.example"), Fixture.leaf("Two", "https://two.example/"), Fixture.list("Dev", [Fixture.leaf("Git", "https://git.example/")])]))
        try w.sync(.init(firstSync: .merge))
        XCTAssertEqual(w.s, w.c)
        return w
    }

    func testChromeEditsReachSafariWithJournal() throws {
        let w = try world()
        let one = w.chromeID("One"), two = w.chromeID("Two"), dev = w.chromeID("Dev")
        _ = w.chrome.apply([
            Op(verb: .create, ref: "new:x", kind: .bookmark, parent: dev, title: "New", url: "https://new.example/"),
            Op(verb: .update, ref: one, kind: .bookmark, title: "Uno", url: "https://uno.example/"),
            Op(verb: .delete, ref: two, kind: .bookmark),
        ])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(w.safari.journal.map { $0["Type"] as! String }.sorted(), ["Add", "Delete", "Modify"])
        XCTAssertEqual(try w.safari.snapshot().pendingUploads, 3)
        let del = w.safari.journal.first { $0["Type"] as? String == "Delete" }!
        XCTAssertNotNil(del["BookmarkServerID"]); XCTAssertNotNil(del["DeletedBookmarkSyncData"])
        XCTAssertTrue(try w.sync().isEmpty)
    }

    func testSafariEditsReachChrome() throws {
        let w = try world()
        try w.safari.edit([
            Op(verb: .move, ref: w.safariID("Git"), kind: .bookmark, parent: RootRef.bar, after: w.safariID("One")),
            Op(verb: .delete, ref: w.safariID("Dev"), kind: .folder),
            Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.other, title: "Top"),
            Op(verb: .create, ref: "new:g", kind: .bookmark, parent: "new:f", title: "In", url: "https://in.example/"),
        ])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(w.c, ["root:bar", "  One|https://one.example/", "  Git|https://git.example/", "  Two|https://two.example/", "root:other", "  Top|folder", "    In|https://in.example/"])
    }

    func testMoveIsOneJournaledMoveNotADelete() throws {
        let w = try world()
        let one = w.chromeID("One")
        w.chrome.detach(one); w.chrome.place(one, w.chromeID("Dev"), after: nil)
        try w.sync()
        XCTAssertEqual(w.safari.journal.count, 1)
        XCTAssertEqual(w.safari.journal[0]["Type"] as? String, "Modify")
        XCTAssertEqual(w.safari.journal[0]["IsMove"] as? Bool, true)
    }

    func testEditBeatsDeleteAndAddKeepsDeletedFolder() throws {
        let w = try world()
        _ = w.chrome.apply([Op(verb: .delete, ref: w.chromeID("One"), kind: .bookmark), Op(verb: .delete, ref: w.chromeID("Git"), kind: .bookmark), Op(verb: .delete, ref: w.chromeID("Dev"), kind: .folder)])
        try w.safari.edit([
            Op(verb: .update, ref: w.safariID("One"), kind: .bookmark, title: "Edited", url: "https://one.example"),
            Op(verb: .create, ref: "new:n", kind: .bookmark, parent: w.safariID("Dev"), title: "Fresh", url: "https://fresh.example/"),
        ])
        try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual(w.c, ["root:bar", "  Edited|https://one.example/", "  Two|https://two.example/", "  Dev|folder", "    Fresh|https://fresh.example/", "root:other"])
    }

    /// Filed elsewhere in one browser, while the other deleted it along with its old folder.
    func testMoveBeatsDelete() throws {
        for side in Side.allCases {
            let w = try world()
            let move = { (id: (String) -> String) in [Op(verb: .move, ref: id("Git"), kind: .bookmark, parent: RootRef.bar)] }
            let delete = { (id: (String) -> String) in [Op(verb: .delete, ref: id("Git"), kind: .bookmark), Op(verb: .delete, ref: id("Dev"), kind: .folder)] }
            try w.safari.edit((side == .safari ? move : delete)(w.safariID))
            _ = w.chrome.apply((side == .chrome ? move : delete)(w.chromeID))
            try w.sync()
            XCTAssertEqual(w.s, ["root:bar", "  Git|https://git.example/", "  One|https://one.example/", "  Two|https://two.example/", "root:other"], "moved in \(side.name)")
            XCTAssertEqual(w.s, w.c)
            XCTAssertTrue(try w.sync().isEmpty)
        }
    }

    /// Chrome's Mobile Bookmarks isn't in the baseline as long as it's empty.
    func testMoveIntoEmptyMobileBookmarksBeatsDelete() throws {
        let w = try world()
        w.chrome.tree.nodes["3"] = FlatNode(id: "3", kind: .folder, title: "Mobile Bookmarks", url: nil, parent: RootRef.other, permanent: true)
        w.chrome.tree.children["3"] = []
        w.chrome.tree.children[RootRef.other] = ["3"]
        try w.sync()
        _ = w.chrome.apply([Op(verb: .move, ref: w.chromeID("One"), kind: .bookmark, parent: "3")])
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("One"), kind: .bookmark)])
        try w.sync()
        XCTAssertEqual(Array(w.s.suffix(3)), ["root:other", "  Mobile Bookmarks|folder", "    One|https://one.example/"])
        XCTAssertEqual(w.s, w.c)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// The same bookmark added in both browsers to a folder that one of them has moved into a new one.
    func testSameAdditionInAFolderMovedIntoANewOneIsNotDuplicated() throws {
        for side in Side.allCases {
            let w = try world()
            let move = { (id: (String) -> String) in [Op(verb: .create, ref: "new:n", kind: .folder, parent: RootRef.other, title: "Outer"), Op(verb: .move, ref: id("Dev"), kind: .folder, parent: "new:n")] }
            let add = { (id: (String) -> String) in [Op(verb: .create, ref: "new:z", kind: .bookmark, parent: id("Dev"), title: "Z", url: "https://z.example/")] }
            try w.safari.edit((side == .safari ? move(w.safariID) : []) + add(w.safariID))
            _ = w.chrome.apply((side == .chrome ? move(w.chromeID) : []) + add(w.chromeID))
            try w.sync()
            XCTAssertEqual(w.s.filter { $0.contains("Z|") }.count, 1, "moved in \(side.name)")
            XCTAssertEqual(w.s, w.c)
        }
    }

    func testFirstSyncModes() throws {
        for mode in FirstSync.allCases {
            let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/"), Fixture.leaf("B", "https://b.example/")]))
            _ = w.chrome.apply([
                Op(verb: .create, ref: "new:c", kind: .bookmark, parent: RootRef.bar, title: "C", url: "https://c.example/"),
                Op(verb: .create, ref: "new:a", kind: .bookmark, parent: RootRef.other, title: "A", url: "https://a.example/"),
            ])
            let s = w.s, c = w.c
            try w.sync(.init(firstSync: mode))
            XCTAssertEqual(w.s, w.c)
            switch mode {
            case .keepSafari: XCTAssertEqual(w.c, s)
            case .keepChrome: XCTAssertEqual(w.s, c)
            case .merge: XCTAssertEqual(w.c.filter { $0.contains("|") }.count, 3, "A must not be duplicated")
            }
        }
    }

    func testReissuedIDsAreNotDeletions() throws {
        let w = try world()
        let fresh = FakeChrome(); fresh.next = 9000
        func copy(_ from: String, _ to: String) {
            var prev: String?
            for id in w.chrome.tree.children[from]! {
                let n = w.chrome.tree.nodes[id]!
                prev = fresh.apply([Op(verb: .create, ref: "new:t", kind: n.kind, parent: to, after: prev, title: n.title, url: n.url)])[0].id
                if n.kind == .folder { copy(id, prev!) }
            }
        }
        RootRef.all.forEach { copy($0, $0) }
        w.chrome.tree = fresh.tree
        XCTAssertTrue(try w.sync().isEmpty)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// What looks like a second copy, but takes the place of something that was changed, is new.
    func testNewBookmarkThatLooksLikeOneBeforeItsEditIsCopied() throws {
        let w = World(try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/")]))
        try w.sync(.init(firstSync: .merge))
        let a = w.chromeID("A")
        _ = w.chrome.apply([Op(verb: .update, ref: a, kind: .bookmark, title: "Z", url: "https://z.example/"),
                            Op(verb: .create, ref: "new:x", kind: .bookmark, parent: RootRef.bar, after: a, title: "A", url: "https://a.example/")])
        let want = w.c
        try w.sync()
        XCTAssertEqual(w.s, want)
        XCTAssertEqual(w.c, want)
        XCTAssertTrue(try w.sync().isEmpty)
    }

    /// Deleting either of two folders that look the same leaves the other one, with everything in it.
    func testDeletingOneOfTwoFoldersThatLookTheSame() throws {
        for which in 0...1 {
            let w = World(try Fixture.make(bar: []))
            func add() -> String {
                let r = w.chrome.apply([Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F"),
                                        Op(verb: .create, ref: "new:a", kind: .bookmark, parent: "new:f", title: "A", url: "https://a.example/")])
                return r[0].id!
            }
            let first = add()
            try w.sync(.init(firstSync: .merge))
            let want = w.c, folder = [first, add()][which]
            XCTAssertTrue(try w.sync().isEmpty)
            _ = w.chrome.apply([Op(verb: .delete, ref: w.chrome.tree.children[folder]![0], kind: .bookmark), Op(verb: .delete, ref: folder, kind: .folder)])
            XCTAssertTrue(try w.sync().isEmpty)
            XCTAssertEqual(w.s, want)
            XCTAssertEqual(w.c, want)
        }
    }

    func testRefusedURLStaysInSafari() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .create, ref: "new:b", kind: .bookmark, parent: RootRef.bar, title: "Odd", url: "bad:thing")])
        for _ in 0..<3 { try w.sync() }
        XCTAssertTrue(try w.sync().isEmpty)
        XCTAssertNoThrow(w.safariID("Odd"))
    }

    func testRestoreDeletions() throws {
        let w = try world(), before = w.s
        w.chrome.tree = FlatTree()
        XCTAssertEqual(Merger.merge(base: w.base, safari: try w.safari.snapshot().tree, chrome: w.chrome.tree).deletions(on: .safari), 3)
        try w.sync(.init(restoreDeletions: true))
        XCTAssertEqual(w.s, before); XCTAssertEqual(w.c, before)
    }

    func testSafariSystemFoldersAreUntouched() throws {
        let w = World(try Fixture.make(bar: [], menu: [Fixture.leaf("M", "https://m.example/")], other: [Fixture.leaf("T", "https://t.example/")]))
        try w.sync(.init(firstSync: .merge))
        XCTAssertFalse(w.c.contains { $0.contains("later") })
        XCTAssertTrue(w.c.contains("  Bookmarks Menu|folder"))
        _ = w.chrome.apply([Op(verb: .create, ref: "new:z", kind: .bookmark, parent: RootRef.other, title: "Z", url: "https://z.example/"),
                            Op(verb: .delete, ref: w.chromeID("M"), kind: .bookmark), Op(verb: .delete, ref: w.chromeID("Bookmarks Menu"), kind: .folder)])
        try w.sync(); try w.sync()
        XCTAssertEqual(w.s, w.c)
        XCTAssertEqual((w.safari.plist["Children"] as! [NSDictionary]).map { $0["Title"] as? String }, ["History", "BookmarksBar", "BookmarksMenu", "com.apple.ReadingList", nil, nil])
    }

    /// Safari's Bookmarks Menu is always there, even when it's empty and Safari doesn't show it.
    func testBookmarksMenuFolderInChromeFillsSafarisEmptyMenu() throws {
        func menu(_ w: World) -> [String] {
            let kids = w.safari.plist["Children"] as! [NSDictionary]
            XCTAssertEqual(kids.filter { ["Bookmarks Menu", "BookmarksMenu"].contains($0["Title"] as? String) }.count, 1, "a second Bookmarks Menu")
            return (kids.first { $0["Title"] as? String == "BookmarksMenu" }!["Children"] as! [NSDictionary]).map { ($0["URIDictionary"] as! NSDictionary)["title"] as! String }
        }
        // On a first sync.
        var w = World(try Fixture.make())
        _ = w.chrome.apply([Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.other, title: "Bookmarks Menu"),
                            Op(verb: .create, ref: "new:n", kind: .bookmark, parent: "new:f", title: "N", url: "https://n.example/")])
        try w.sync(.init(firstSync: .merge))
        XCTAssertEqual(menu(w), ["N"])
        XCTAssertTrue(try w.sync().isEmpty)
        // Emptied in Safari while something was added to it in Chrome.
        w = World(try Fixture.make(menu: [Fixture.leaf("M", "https://m.example/")]))
        try w.sync(.init(firstSync: .merge))
        try w.safari.edit([Op(verb: .delete, ref: w.safariID("M"), kind: .bookmark)])
        _ = w.chrome.apply([Op(verb: .create, ref: "new:n", kind: .bookmark, parent: w.chromeID("Bookmarks Menu"), title: "N", url: "https://n.example/")])
        try w.sync()
        XCTAssertEqual(menu(w), ["N"])
        XCTAssertEqual(w.s, w.c)
        XCTAssertTrue(try w.sync().isEmpty)
        // An empty menu isn't copied to Chrome.
        w = World(try Fixture.make(other: [Fixture.leaf("T", "https://t.example/")]))
        try w.sync(.init(firstSync: .merge))
        XCTAssertEqual(w.c, ["root:bar", "root:other", "  T|https://t.example/"])
        XCTAssertTrue(try w.sync().isEmpty)
    }

    func testStoreRefusesStaleLockedMigratingAndForeignFiles() throws {
        let s = try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/")])
        let op = Op(verb: .create, ref: "new:b", kind: .bookmark, parent: RootRef.bar, title: "B", url: "https://b.example/")
        XCTAssertThrowsError(try s.apply([op], expecting: "stale") { _ in }) { XCTAssertEqual($0 as? SafariError, .changedUnderneath) }
        let lock = s.url.deletingLastPathComponent().appending(path: "lock")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path), "lock must be released on failure")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        XCTAssertThrowsError(try s.edit([op])) { XCTAssertEqual($0 as? SafariError, .busy) }
        // Its owner died before it could say who it is. Not even a restart would remove it.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: lock.path)
        XCTAssertEqual(try s.edit([op]).map(\.ok), [true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertThrowsError(try Fixture.make(state: 1).edit([op])) { XCTAssertEqual($0 as? SafariError, .migrating) }
        try Data("junk".utf8).write(to: s.url)
        XCTAssertThrowsError(try s.snapshot())
    }

    func testJournalCoalescesLikeSafari() throws {
        let s = try Fixture.make(bar: [Fixture.leaf("A", "https://a.example/"), Fixture.leaf("B", "https://b.example/"), Fixture.leaf("C", "https://c.example/")])
        func id(_ t: String) throws -> String { try s.snapshot().tree.nodes.values.first { $0.title == t }!.id }
        let a = try id("A"), b = try id("B"), c = try id("C")
        func summary() -> [String] {
            s.journal.map { e in "\(e["Type"]!) \(e["BookmarkUUID"] as! String == a ? "A" : e["BookmarkUUID"] as! String == b ? "B" : e["BookmarkUUID"] as! String == c ? "C" : "new")\(e["IsMove"] != nil ? " move" : "")" }
        }
        try s.edit([
            Op(verb: .update, ref: a, kind: .bookmark, title: "A1", url: "https://a.example/"),
            Op(verb: .update, ref: a, kind: .bookmark, title: "A2", url: "https://a.example/"),
            Op(verb: .move, ref: b, kind: .bookmark, parent: RootRef.other),
            Op(verb: .create, ref: "new:n", kind: .bookmark, parent: RootRef.bar, title: "N", url: "https://n.example/"),
            Op(verb: .update, ref: "new:n", kind: .bookmark, title: "N2", url: "https://n.example/"),
            Op(verb: .delete, ref: "new:n", kind: .bookmark),
        ])
        XCTAssertEqual(summary(), ["Modify A", "Modify B move"], "repeated edits coalesce, and an add deleted before upload leaves nothing")
        // A later run starts from the journal on disk.
        try s.edit([
            Op(verb: .move, ref: b, kind: .bookmark, parent: RootRef.bar),
            Op(verb: .update, ref: b, kind: .bookmark, title: "B1", url: "https://b.example/"),
            Op(verb: .delete, ref: a, kind: .bookmark),
            Op(verb: .update, ref: c, kind: .bookmark, title: "C1", url: "https://c.example/"),
        ])
        XCTAssertEqual(summary(), ["Modify B move", "Modify B", "Delete A", "Modify C"])
        XCTAssertNotNil(s.journal[2]["DeletedBookmarkSyncData"])
        XCTAssertEqual(try s.snapshot().pendingUploads, 4)
    }

    func testWithoutICloudNothingIsJournaled() throws {
        let s = try Fixture.make(icloud: false)
        XCTAssertNil(try s.snapshot().pendingUploads)
        try s.edit([Op(verb: .create, ref: "new:b", kind: .bookmark, parent: RootRef.bar, title: "B", url: "https://b.example/")])
        XCTAssertTrue(s.journal.isEmpty)
        XCTAssertNil(try s.snapshot().pendingUploads)
    }

    // MARK: - Fuzz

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

    /// Chrome may rename, move or delete its "Bookmarks Menu" folder, and Safari can't follow. So: syncing
    /// must settle, with the same bookmarks in both browsers.
    func testFuzzBookmarksMenu() throws {
        for seed in 0..<60 {
            var g = RNG(s: UInt64(seed))
            let w = World(try Fixture.make(menu: seed % 2 == 0 ? [] : [Fixture.leaf("M", "https://m.example/")]))
            defer { try? FileManager.default.removeItem(at: w.safari.url.deletingLastPathComponent()) }
            func links(_ o: [String]) -> [String] { o.filter { !$0.hasSuffix("|folder") }.map { $0.trimmingCharacters(in: .whitespaces) }.sorted() }
            if seed % 3 == 0 { _ = w.chrome.apply([Op(verb: .create, ref: "new:m", kind: .folder, parent: RootRef.other, title: "Bookmarks Menu")]) }
            for round in 0..<6 {
                let label = "seed \(seed) round \(round)"
                try randomEdits(try w.safari.snapshot().tree, &g, count: 4, refusable: false, menu: true) { try w.safari.edit($0); return try w.safari.snapshot().tree }
                randomEdits(w.chrome.tree, &g, count: 4, refusable: false) { _ = w.chrome.apply($0); return w.chrome.tree }
                try w.sync(round == 0 ? .init(firstSync: .merge) : .init())
                var left = 4
                while left > 0, try !w.sync().isEmpty { left -= 1 }
                XCTAssertGreaterThan(left, 0, label + " doesn't settle")
                if w.twins { XCTAssertEqual(Set(links(w.s)), Set(links(w.c)), label) } else { XCTAssertEqual(links(w.s), links(w.c), label) }
            }
        }
    }

    /// `FUZZ_FROM` starts at a later seed, so a long run can be split over several processes.
    private var seeds: Range<Int> {
        let env = ProcessInfo.processInfo.environment, from = Int(env["FUZZ_FROM"] ?? "") ?? 0
        return from..<(from + (Int(env["FUZZ_SEEDS"] ?? "") ?? 150))
    }

    /// Chrome drops out of a run, and then Safari is edited before the retry. Safari already held the merged
    /// result, so Chrome must become exactly Safari: nothing deleted there may come back.
    func testFuzzSafariEditsBeforeTheRetry() throws {
        for seed in seeds {
            var g = RNG(s: UInt64(seed))
            let w = World(try Fixture.make())
            defer { try? FileManager.default.removeItem(at: w.safari.url.deletingLastPathComponent()) }
            func safariEdit(_ n: Int) throws { try randomEdits(try w.safari.snapshot().tree, &g, count: n, refusable: false, alike: seed % 4 == 0) { try w.safari.edit($0); return try w.safari.snapshot().tree } }
            try safariEdit(12); randomEdits(w.chrome.tree, &g, count: 12, refusable: false) { _ = w.chrome.apply($0); return w.chrome.tree }
            for round in 0..<6 {
                w.chrome.failAfter = Int.random(in: 0..<6, using: &g)
                try w.sync(round == 0 ? .init(firstSync: FirstSync.allCases[seed % 3]) : .init())
                w.chrome.failAfter = .max
                try safariEdit(3)
                let want = w.s
                try w.sync()
                if w.s != want || !w.same(w.c, want) { return XCTFail("seed \(seed) round \(round)\nwant \(want)\nSafari \(w.s)\nChrome \(w.c)") }
                try safariEdit(4); randomEdits(w.chrome.tree, &g, count: 4, refusable: false) { _ = w.chrome.apply($0); return w.chrome.tree }
            }
        }
    }

    func testFuzzConvergence() throws {
        for seed in seeds {
            var g = RNG(s: UInt64(seed))
            // With URLs Chrome refuses, a folder deleted in Chrome legitimately returns if it still
            // holds a Safari-only bookmark, so those seeds check convergence but not exact mirroring.
            let odd = seed % 2 == 1
            let alike = seed % 8 > 5 // With second copies in one folder, which aren't copied.
            let w = World(try Fixture.make())
            defer { try? FileManager.default.removeItem(at: w.safari.url.deletingLastPathComponent()) }
            func safariEdit(_ n: Int) throws { try randomEdits(try w.safari.snapshot().tree, &g, count: n, refusable: odd, alike: alike) { try w.safari.edit($0); return try w.safari.snapshot().tree } }
            func chromeEdit(_ n: Int) { randomEdits(w.chrome.tree, &g, count: n, refusable: false, alike: alike) { _ = w.chrome.apply($0); return w.chrome.tree } }
            /// A run Chrome drops out of, then the retry. Safari already holds the merged result, so the
            /// retry may change only Chrome.
            func syncInterrupted(_ label: String, _ options: MergeOptions = .init()) throws {
                w.chrome.failAfter = Int.random(in: 0..<6, using: &g); try w.sync(options)
                w.chrome.failAfter = .max
                XCTAssertTrue(try w.sync().ops[0].isEmpty, label + ": the retry changed Safari")
            }
            try safariEdit(12); chromeEdit(12)
            let mode = FirstSync.allCases[seed / 2 % 3], mine = w.s, theirs = w.c
            if seed % 4 < 2 { try w.sync(.init(firstSync: mode)) } else { try syncInterrupted("seed \(seed) \(mode)", .init(firstSync: mode)) }
            if !odd, mode != .merge { XCTAssertEqual(w.s, mode == .keepSafari ? mine : theirs, "seed \(seed) \(mode)") }
            for round in 0..<6 {
                let label = "seed \(seed) round \(round)"
                XCTAssertTrue(w.same(w.s, w.c), label)
                XCTAssertTrue(try w.sync().isEmpty, label + " not quiescent")
                // A copy may take the place of what is moved away from next to it.
                let exact = !odd && !w.twins
                switch round % 3 {
                case 0: // Safari alone: Chrome must become exactly Safari.
                    try safariEdit(5); let want = w.s
                    if round == 0 { try w.sync() } else { try syncInterrupted(label) }
                    if exact { XCTAssertTrue(w.same(w.c, want), label); XCTAssertEqual(w.s, want, label) }
                case 1: // Chrome alone: Safari must become exactly Chrome.
                    chromeEdit(5); let want = w.c; try w.sync(); if exact { XCTAssertTrue(w.same(w.s, want), label); XCTAssertEqual(w.c, want, label) }
                default: // Both at once, with Chrome disconnecting part-way.
                    try safariEdit(4); chromeEdit(4)
                    try syncInterrupted(label); try w.sync()
                }
                if !w.same(w.s, w.c) { return XCTFail("diverged: \(label)\nSafari \(w.s)\nChrome \(w.c)") }
            }
        }
    }
}
