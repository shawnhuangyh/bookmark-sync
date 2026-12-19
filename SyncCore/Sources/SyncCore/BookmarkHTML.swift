import Foundation

/// The Netscape bookmark file format, as Chrome exports it. Chrome and Safari both import it, so a
/// backup in this format can be restored by hand: in Chrome, Bookmarks and Lists → Import Bookmarks
/// and Settings → Bookmarks HTML File; in Safari, File → Import From → Bookmarks HTML File.
public enum BookmarkHTML {
    /// The bar becomes the toolbar folder; everything in "other" goes at the top level.
    public static func render(_ tree: FlatTree, barTitle: String) -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        func items(in parent: String, depth: Int) {
            let pad = String(repeating: "    ", count: depth)
            for id in tree.children[parent] ?? [] {
                guard let n = tree.nodes[id] else { continue }
                if n.permanent, (tree.children[id] ?? []).isEmpty { continue }
                if n.kind == .folder {
                    out += "\(pad)<DT><H3>\(escape(n.title))</H3>\n\(pad)<DL><p>\n"
                    items(in: id, depth: depth + 1)
                    out += "\(pad)</DL><p>\n"
                } else {
                    out += "\(pad)<DT><A HREF=\"\(escape(n.url ?? ""))\">\(escape(n.title))</A>\n"
                }
            }
        }
        out += "    <DT><H3 PERSONAL_TOOLBAR_FOLDER=\"true\">\(escape(barTitle))</H3>\n    <DL><p>\n"
        items(in: RootRef.bar, depth: 2)
        out += "    </DL><p>\n"
        items(in: RootRef.other, depth: 1)
        out += "</DL><p>\n"
        return out
    }

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for c in s.unicodeScalars { // Not characters: "&" plus a combining mark is one character that isn't "&".
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }
}
