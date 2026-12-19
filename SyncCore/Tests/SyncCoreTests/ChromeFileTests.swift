import XCTest
@testable import SyncCore

final class ChromeFileTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "bsync-chrome-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, bar: String, mobile: [String] = []) throws {
        func root(_ id: String, _ kids: [String]) -> [String: Any] {
            ["id": id, "type": "folder", "name": "", "children": kids.enumerated().map { ["id": "\(id)\($0)", "type": "url", "name": $1, "url": "https://\($1).example/"] }]
        }
        let file: [String: Any] = ["checksum": "x", "version": 1, "roots": [
            "bookmark_bar": root("1", [bar]),
            "other": ["id": "2", "type": "folder", "name": "", "children": [["id": "20", "type": "folder", "name": "Dev", "children": []]]],
            "synced": root("3", mobile),
            "sync_transaction_version": "7", // Older Chrome wrote this string among the roots.
        ]]
        try JSONSerialization.data(withJSONObject: file).write(to: dir.appending(path: name))
    }

    func testReadsBookmarksAndMobileFolder() throws {
        try write("Bookmarks", bar: "local")
        XCTAssertEqual(outline(try ChromeFile.tree(profile: dir)), ["root:bar", "  local|https://local.example/", "root:other", "  Dev|folder"], "an empty Mobile Bookmarks folder is left out, as the extension does")
        try write("Bookmarks", bar: "local", mobile: ["phone"])
        let t = try ChromeFile.tree(profile: dir)
        XCTAssertEqual(outline(t).suffix(2), ["  Mobile Bookmarks|folder", "    phone|https://phone.example/"])
        XCTAssertTrue(t.nodes["3"]!.permanent)
    }

    func testPrefersAccountBookmarks() throws {
        try write("Bookmarks", bar: "local")
        try write("AccountBookmarks", bar: "account")
        XCTAssertEqual(outline(try ChromeFile.tree(profile: dir))[1], "  account|https://account.example/")
    }

    func testExplainsMissingOrEncryptedFiles() throws {
        XCTAssertThrowsError(try ChromeFile.tree(profile: dir)) { XCTAssertTrue($0.localizedDescription.contains("no Chrome bookmarks")) }
        try Data([1]).write(to: dir.appending(path: "EncryptedBookmarks2"))
        XCTAssertThrowsError(try ChromeFile.tree(profile: dir)) { XCTAssertTrue($0.localizedDescription.contains("encrypted")) }
    }

    func testBackupIsABookmarksHTMLFile() {
        let t = FlatTree(bar: [Node(id: "a", kind: .bookmark, title: "A & <B>", url: "https://a.example/?q=\"1\"&r=2")],
                         other: [Node(id: "f", kind: .folder, title: "Dev's", children: [Node(id: "g", kind: .bookmark, title: "Git", url: "https://git.example/")]),
                                 Node(id: "t", kind: .bookmark, title: "Top", url: "https://top.example/")])
        XCTAssertEqual(BookmarkHTML.render(t, barTitle: "Bookmarks Bar"), """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Bookmarks Bar</H3>
            <DL><p>
                <DT><A HREF="https://a.example/?q=&quot;1&quot;&amp;r=2">A &amp; &lt;B&gt;</A>
            </DL><p>
            <DT><H3>Dev&#39;s</H3>
            <DL><p>
                <DT><A HREF="https://git.example/">Git</A>
            </DL><p>
            <DT><A HREF="https://top.example/">Top</A>
        </DL><p>

        """)
    }

    func testBackupEscapesMarkupFollowedByACombiningMark() {
        XCTAssertEqual(BookmarkHTML.escape("a<\u{338}b \"\u{301} &\u{fe0f}"), "a&lt;\u{338}b &quot;\u{301} &amp;\u{fe0f}")
    }
}
