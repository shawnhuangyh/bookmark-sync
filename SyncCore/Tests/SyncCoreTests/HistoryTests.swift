import XCTest
@testable import SyncCore

final class HistoryTests: XCTestCase {
    func world() throws -> World {
        let w = World(try Fixture.make(bar: [Fixture.leaf("One", "https://one.example"), Fixture.leaf("Two", "https://two.example/"), Fixture.list("Dev", [Fixture.leaf("Git", "https://git.example/")])]))
        try w.sync(.init(firstSync: .merge))
        return w
    }

    func titles(_ r: SyncRecord) -> [String] { r.rows.map { ($0.sides[0].after ?? $0.sides[0].before ?? $0.sides[1].after ?? $0.sides[1].before)!.title } }
    func row(_ r: SyncRecord, _ title: String) -> SyncRecord.Row {
        r.rows.first { $0.sides.contains { $0.before?.title == title || $0.after?.title == title } }!
    }

    func testFirstSyncIsRecorded() throws {
        let r = try world().record!
        XCTAssertEqual(r.firstSync, .merge)
        XCTAssertEqual(r.count(.create, on: .chrome), 4)
        XCTAssertEqual(r.count(.create, on: .safari), 0)
        XCTAssertEqual(titles(r), ["One", "Two", "Dev", "Git"], "a folder's items come after the folder's own group")
        XCTAssertEqual(r.folders[RootRef.bar], [[RootRef.bar], [RootRef.bar]])
    }

    func testChromeEditsShowAsChangesToSafari() throws {
        let w = try world()
        let dev = w.chromeID("Dev")
        _ = w.chrome.apply([
            Op(verb: .create, ref: "new:x", kind: .bookmark, parent: dev, title: "New", url: "https://new.example/"),
            Op(verb: .update, ref: w.chromeID("One"), kind: .bookmark, title: "Uno", url: "https://one.example/"),
            Op(verb: .delete, ref: w.chromeID("Two"), kind: .bookmark),
            Op(verb: .move, ref: w.chromeID("Git"), kind: .bookmark, parent: RootRef.bar, after: w.chromeID("One")),
        ])
        try w.sync()
        let r = w.record!
        XCTAssertNil(r.firstSync)
        XCTAssertEqual(titles(r), ["Uno", "Two", "Git", "New"], "deleted items stay where they were")
        XCTAssertEqual(r.rows.map(\.sides[1].verbs), [[], [], [], []], "the changes came from Chrome")

        let one = row(r, "Uno")
        XCTAssertEqual(one.sides[0].verbs, [.update])
        XCTAssertEqual(one.sides[0].before?.title, "One")
        XCTAssertEqual(one.sides[0].after?.title, "Uno")
        XCTAssertEqual(one.sides[1].before?.title, "Uno")

        let two = row(r, "Two")
        XCTAssertEqual(two.sides[0].verbs, [.delete])
        XCTAssertNil(two.sides[0].after)
        XCTAssertNil(two.sides[1].before)

        let git = row(r, "Git")
        XCTAssertEqual(git.sides[0].verbs, [.move])
        XCTAssertEqual(git.sides[0].movedFrom, [RootRef.bar, "Dev"])
        XCTAssertEqual(git.folder, RootRef.bar)

        let new = row(r, "New")
        XCTAssertEqual(new.sides[0].verbs, [.create])
        XCTAssertNil(new.sides[0].before)
        XCTAssertEqual(new.sides[0].after, .init(title: "New", url: "https://new.example/"))
        XCTAssertEqual(r.folders[new.folder], [[RootRef.bar, "Dev"], [RootRef.bar, "Dev"]])

        XCTAssertEqual(try JSONDecoder().decode(SyncRecord.self, from: JSONEncoder().encode(r)), r)
    }

    func testHeadline() throws {
        let w = try world()
        XCTAssertEqual(w.record!.headline, "First sync")
        func after(_ ops: Op...) throws -> String {
            _ = w.chrome.apply(ops)
            try w.sync()
            return w.record!.headline
        }
        XCTAssertEqual(try after(Op(verb: .create, ref: "new:x", kind: .bookmark, parent: RootRef.bar, title: "New", url: "https://new.example/")), "Added “New” to Safari")
        XCTAssertEqual(try after(Op(verb: .update, ref: w.chromeID("New"), kind: .bookmark, title: "Newer", url: "https://new.example/")), "Edited “Newer” in Safari")
        XCTAssertEqual(try after(Op(verb: .move, ref: w.chromeID("Newer"), kind: .bookmark, parent: RootRef.bar, after: w.chromeID("Two"))), "Reordered “Newer” in Safari")
        XCTAssertEqual(try after(Op(verb: .move, ref: w.chromeID("Newer"), kind: .bookmark, parent: w.chromeID("Dev"))), "Moved “Newer” in Safari")
        XCTAssertEqual(try after(Op(verb: .delete, ref: w.chromeID("One"), kind: .bookmark), Op(verb: .delete, ref: w.chromeID("Two"), kind: .bookmark)), "Deleted 2 bookmarks from Safari")
        XCTAssertEqual(try after(Op(verb: .create, ref: "new:f", kind: .folder, parent: RootRef.bar, title: "F"), Op(verb: .delete, ref: w.chromeID("Git"), kind: .bookmark)), "2 changes in Safari")

        try w.safari.edit([Op(verb: .create, ref: "new:o", kind: .bookmark, parent: RootRef.bar, title: "Odd", url: "bad:thing")])
        try w.sync()
        XCTAssertEqual(w.record!.headline, "Couldn't add “Odd” to Chrome")
    }

    func testDeletedFolderAndRefusedURL() throws {
        let w = try world()
        try w.safari.edit([
            Op(verb: .delete, ref: w.safariID("Git"), kind: .bookmark),
            Op(verb: .delete, ref: w.safariID("Dev"), kind: .folder),
            Op(verb: .create, ref: "new:o", kind: .bookmark, parent: RootRef.bar, title: "Odd", url: "bad:thing"),
        ])
        try w.sync()
        let r = w.record!
        XCTAssertEqual(titles(r), ["Odd", "Dev", "Git"])
        XCTAssertEqual(r.failures, 1)

        let odd = row(r, "Odd")
        XCTAssertEqual(odd.sides[1].verbs, [.create])
        XCTAssertEqual(odd.sides[1].error, "Invalid URL.")
        XCTAssertNil(odd.sides[1].after)

        let dev = row(r, "Dev"), git = row(r, "Git")
        XCTAssertEqual(dev.kind, .folder)
        XCTAssertEqual(dev.sides[1].verbs, [.delete])
        XCTAssertEqual(git.folder, dev.id)
        XCTAssertEqual(r.folders[dev.id], [[RootRef.bar, "Dev"], [RootRef.bar, "Dev"]], "a deleted folder keeps its old path")
    }

    func testDisconnectShowsWhatWasNotDone() throws {
        let w = try world()
        try w.safari.edit([Op(verb: .update, ref: w.safariID("One"), kind: .bookmark, title: "Uno", url: "https://one.example/")])
        w.chrome.failAfter = 0
        try w.sync()
        let one = row(w.record!, "Uno")
        XCTAssertEqual(one.sides[1].error, "disconnected")
        XCTAssertEqual(one.sides[1].after?.title, "One", "a failed change leaves the item as it was")
    }
}
