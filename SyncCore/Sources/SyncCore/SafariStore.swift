import CryptoKit
import Foundation

public enum SafariError: LocalizedError, Equatable {
    case noAccess, unreadable(String), busy, changedUnderneath, migrating
    public var errorDescription: String? {
        switch self {
        case .noAccess: "Bookmark Sync needs Full Disk Access to read Safari's bookmarks."
        case .unreadable(let why): "Safari's bookmarks file isn't in the expected format (\(why)). Nothing was changed."
        case .busy: "Safari's bookmarks are locked by another process."
        case .changedUnderneath: "Safari's bookmarks changed during the sync."
        case .migrating: "iCloud is still setting up Safari bookmarks."
        }
    }
}

/// Reads and edits Safari's Bookmarks.plist the way Safari does: under its lock, and recording each
/// edit in `Sync.Changes`, the journal SafariBookmarksSyncAgent uploads to iCloud. Edits that skip
/// the journal never reach other devices and can be reverted by the next download.
public final class SafariStore: Sendable {
    public struct Snapshot: Sendable {
        public let tree: FlatTree
        public let fingerprint: String
        /// Journaled edits iCloud hasn't taken yet; `nil` when Safari doesn't sync bookmarks with iCloud.
        public let pendingUploads: Int?
    }

    public static var defaultURL: URL { Paths.home.appending(path: "Library/Safari/Bookmarks.plist") }
    public let url: URL
    private let lockTimeout: TimeInterval

    public init(url: URL = SafariStore.defaultURL, lockTimeout: TimeInterval = 10) { self.url = url; self.lockTimeout = lockTimeout }

    public func snapshot() throws -> Snapshot {
        let data = try read()
        let doc = try Document(data)
        return Snapshot(tree: try doc.tree(), fingerprint: Self.fingerprint(data), pendingUploads: doc.pendingUploads)
    }

    /// Applies `ops` only if the file is still exactly what `fingerprint` describes.
    public func apply(_ ops: [Op], expecting fingerprint: String, backup: (Data) throws -> Void) throws -> [OpResult] {
        guard !ops.isEmpty else { return [] }
        let lock = try SafariLock(directory: url.deletingLastPathComponent(), timeout: lockTimeout)
        defer { lock.release() }
        let data = try read()
        guard Self.fingerprint(data) == fingerprint else { throw SafariError.changedUnderneath }
        let doc = try Document(data)
        guard !doc.isMigrating else { throw SafariError.migrating }
        try backup(data)
        let results = ops.map(doc.apply)
        // Saving the file unchanged would still look like an edit in Safari, and start another sync.
        guard results.contains(where: \.ok) else { return results }
        let out = try doc.serialized()
        _ = try Document(out).tree() // Never save something we couldn't read back.
        let temp = url.deletingLastPathComponent().appending(path: ".BookmarkSync-\(UUID().uuidString).plist")
        do {
            try out.write(to: temp)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return results
    }

    private func read() throws -> Data {
        do { return try Data(contentsOf: url) } catch let e as CocoaError where e.code == .fileReadNoPermission { throw SafariError.noAccess }
    }

    static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: - Document

    private final class Document {
        private let root: NSMutableDictionary
        private var format = PropertyListSerialization.PropertyListFormat.binary
        private var index: [String: (node: NSMutableDictionary, parent: NSMutableDictionary)] = [:]
        private let bar: NSMutableDictionary
        private let menu: NSMutableDictionary?
        private let recordsChanges: Bool
        private var created: [String: String] = [:]
        private var journal: Journal?

        init(_ data: Data) throws {
            guard let r = try? PropertyListSerialization.propertyList(from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary else { throw SafariError.unreadable("not a property list") }
            guard (r["WebBookmarkFileVersion"] as? Int) == 1 else { throw SafariError.unreadable("unknown version") }
            func special(_ title: String) -> NSMutableDictionary? {
                (r["Children"] as? [NSMutableDictionary])?.first { $0["Title"] as? String == title && $0["WebBookmarkType"] as? String == "WebBookmarkTypeList" }
            }
            guard let b = special("BookmarksBar") else { throw SafariError.unreadable("no Favorites folder") }
            root = r; bar = b; menu = special("BookmarksMenu")
            let sync = r["Sync"] as? NSDictionary
            recordsChanges = sync?["CloudKitDSIDAccountHash"] != nil || sync?["CloudKitAccountHash"] != nil
            try indexChildren(of: root)
        }

        var isMigrating: Bool { recordsChanges && ((root["Sync"] as? NSDictionary)?["CloudKitMigrationState"] as? Int) != 3 }
        var pendingUploads: Int? { recordsChanges ? ((root["Sync"] as? NSDictionary)?["Changes"] as? NSArray)?.count ?? 0 : nil }

        private func children(_ n: NSMutableDictionary) -> NSMutableArray {
            if let c = n["Children"] as? NSMutableArray { return c }
            let c = NSMutableArray(); n["Children"] = c; return c
        }
        private func list(_ n: NSMutableDictionary) -> [NSMutableDictionary] { (n["Children"] as? [NSMutableDictionary]) ?? [] }
        private func uuid(_ n: NSMutableDictionary) -> String { n["WebBookmarkUUID"] as? String ?? "" }
        private func isFolder(_ n: NSMutableDictionary) -> Bool { n["WebBookmarkType"] as? String == "WebBookmarkTypeList" }

        private func indexChildren(of p: NSMutableDictionary) throws {
            for c in list(p) {
                let id = uuid(c)
                guard !id.isEmpty else { throw SafariError.unreadable("bookmark without an ID") }
                guard index.updateValue((c, p), forKey: id) == nil else { throw SafariError.unreadable("duplicate ID") }
                try indexChildren(of: c)
            }
        }

        /// Reading List, the History shortcut and anything Safari hides are left alone.
        private func isSystem(_ n: NSMutableDictionary) -> Bool {
            n === bar || n === menu || n["Title"] as? String == "com.apple.ReadingList" || n["ShouldOmitFromUI"] as? Bool == true
                || !["WebBookmarkTypeList", "WebBookmarkTypeLeaf"].contains(n["WebBookmarkType"] as? String)
        }

        func tree() throws -> FlatTree {
            func convert(_ n: NSMutableDictionary) -> Node? {
                if isFolder(n) {
                    if n["ShouldOmitFromUI"] as? Bool == true { return nil }
                    return Node(id: uuid(n), kind: .folder, title: n["Title"] as? String ?? "", children: list(n).compactMap(convert))
                }
                guard n["WebBookmarkType"] as? String == "WebBookmarkTypeLeaf", let u = n["URLString"] as? String else { return nil }
                return Node(id: uuid(n), kind: .bookmark, title: (n["URIDictionary"] as? NSDictionary)?["title"] as? String ?? "", url: u)
            }
            var other = list(root).filter { !isSystem($0) }.compactMap(convert)
            if let menu, var m = convert(menu) { // Even when empty, so a folder in Chrome can match it.
                m.title = "Bookmarks Menu"; m.permanent = true
                other.insert(m, at: 0)
            }
            return FlatTree(bar: list(bar).compactMap(convert), other: other)
        }

        func serialized() throws -> Data {
            if let journal, let sync = root["Sync"] as? NSMutableDictionary {
                journal.compact()
                if journal.changes.count > 0 { sync["Changes"] = journal.changes } else { sync.removeObject(forKey: "Changes") }
            }
            return try PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0)
        }

        // MARK: Editing

        private func resolve(_ ref: String) -> NSMutableDictionary? {
            switch ref {
            case RootRef.bar: bar
            case RootRef.other: root
            default: index[created[ref] ?? ref]?.node
            }
        }

        private func insert(_ n: NSMutableDictionary, into parent: NSMutableDictionary, after: String?) {
            let kids = children(parent)
            var at = after == nil ? 0 : kids.count
            if let after, let prev = resolve(after) {
                let i = kids.indexOfObjectIdentical(to: prev)
                if i != NSNotFound { at = i + 1 }
            }
            if parent === root {
                // Keep Safari's own folders together at the top, but never jump over a user item.
                var firstUser = 0
                while firstUser < kids.count, let c = kids[firstUser] as? NSMutableDictionary, isSystem(c) { firstUser += 1 }
                at = max(at, firstUser)
            }
            kids.insert(n, at: at)
            index[uuid(n)] = (n, parent)
        }

        func apply(_ op: Op) -> OpResult {
            switch op.verb {
            case .create:
                guard let p = op.parent.flatMap(resolve) else { return .failed("folder is missing") }
                let id = UUID().uuidString
                let n: NSMutableDictionary = ["WebBookmarkUUID": id]
                if op.kind == .folder {
                    n["WebBookmarkType"] = "WebBookmarkTypeList"
                    n["Title"] = op.title ?? ""
                    n["Children"] = NSMutableArray()
                } else {
                    n["WebBookmarkType"] = "WebBookmarkTypeLeaf"
                    n["URLString"] = op.url ?? ""
                    n["URIDictionary"] = NSMutableDictionary(dictionary: ["title": op.title ?? ""])
                    n["ReadingListNonSync"] = NSMutableDictionary(dictionary: ["neverFetchMetadata": false])
                    n["dateAdded"] = Date()
                }
                insert(n, into: p, after: op.after)
                created[op.ref] = id
                record("Add", n)
                return OpResult(ok: true, id: id, title: op.title, url: op.url)

            case .update:
                guard let n = resolve(op.ref) else { return .failed("bookmark is missing") }
                if isFolder(n) { n["Title"] = op.title ?? "" } else {
                    let d = (n["URIDictionary"] as? NSMutableDictionary) ?? NSMutableDictionary()
                    d["title"] = op.title ?? ""
                    n["URIDictionary"] = d
                    n["URLString"] = op.url ?? ""
                }
                record("Modify", n, ["ChangedAttributes": isFolder(n) ? ["Title"] : ["Title", "URL"]])
                return OpResult(ok: true, title: op.title, url: op.url)

            case .move:
                guard let n = resolve(op.ref), let old = index[uuid(n)]?.parent, let p = op.parent.flatMap(resolve) else { return .failed("bookmark or folder is missing") }
                var up: NSMutableDictionary? = p
                while let u = up { if u === n { return .failed("can't move a folder into itself") }; up = index[uuid(u)]?.parent }
                children(old).removeObjectIdentical(to: n)
                insert(n, into: p, after: op.after)
                record("Modify", n, ["IsMove": true])
                return OpResult(ok: true)

            case .delete:
                guard let n = resolve(op.ref), let p = index[uuid(n)]?.parent else { return OpResult(ok: true) }
                guard list(n).isEmpty else { return .failed("folder isn't empty") }
                children(p).removeObjectIdentical(to: n)
                index[uuid(n)] = nil
                record("Delete", n)
                return OpResult(ok: true)
            }
        }

        /// Matches what Safari's own BookmarkChangeTracker writes, including how it coalesces.
        private func record(_ type: String, _ n: NSMutableDictionary, _ extra: [String: Any] = [:]) {
            guard recordsChanges, let sync = root["Sync"] as? NSMutableDictionary else { return }
            let journal = self.journal ?? Journal((sync["Changes"] as? NSMutableArray) ?? NSMutableArray())
            self.journal = journal
            let id = uuid(n), own = n["Sync"] as? NSDictionary
            let mine = journal.entries(for: id)
            var add = true
            if type == "Modify" {
                if mine.contains(where: { $0["Type"] as? String == "Add" }) { add = false }
                for c in mine where c["Type"] as? String == "Modify" && (c["IsMove"] as? Bool ?? false) == (extra["IsMove"] != nil) { journal.drop(c, for: id) }
            } else if type == "Delete" {
                mine.forEach { journal.drop($0, for: id) }
                add = own?["ServerID"] != nil // iCloud never heard of it, so there is nothing to delete.
            }
            if add {
                let c = NSMutableDictionary(dictionary: ["Token": UUID().uuidString, "Type": type, "BookmarkType": isFolder(n) ? "Folder" : "Leaf", "BookmarkUUID": id])
                c.addEntries(from: extra)
                if let sid = own?["ServerID"] { c["BookmarkServerID"] = sid }
                if type == "Delete", let d = own?["Data"] { c["DeletedBookmarkSyncData"] = d }
                journal.add(c, for: id)
            }
        }
    }

    /// `Sync.Changes`, indexed by bookmark so coalescing an edit doesn't rescan the whole journal.
    /// Dropped entries leave the array in `compact()`, when the document is saved.
    private final class Journal {
        let changes: NSMutableArray
        private var byID: [String: [NSDictionary]] = [:]
        private var dropped = Set<ObjectIdentifier>()

        init(_ changes: NSMutableArray) {
            self.changes = changes
            for case let c as NSDictionary in changes {
                if let id = c["BookmarkUUID"] as? String { byID[id, default: []].append(c) }
            }
        }

        func entries(for id: String) -> [NSDictionary] { byID[id] ?? [] }
        func add(_ c: NSDictionary, for id: String) { changes.add(c); byID[id, default: []].append(c) }
        func drop(_ c: NSDictionary, for id: String) { dropped.insert(ObjectIdentifier(c)); byID[id]?.removeAll { $0 === c } }

        func compact() {
            guard !dropped.isEmpty else { return }
            changes.setArray(changes.filter { !dropped.contains(ObjectIdentifier($0 as AnyObject)) })
            dropped = []
        }
    }
}

private extension NSMutableArray {
    func removeObjectIdentical(to o: Any) {
        let i = indexOfObjectIdentical(to: o)
        if i != NSNotFound { removeObject(at: i) }
    }
}

/// Safari's cooperative lock: a `lock` directory holding details.plist. Creating it is atomic.
final class SafariLock {
    private let dir: URL

    init(directory: URL, timeout: TimeInterval) throws {
        dir = directory.appending(path: "lock")
        let deadline = Date().addingTimeInterval(timeout)
        while mkdir(dir.path, 0o755) != 0 {
            let code = errno
            if code == EPERM || code == EACCES { throw SafariError.noAccess }
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            if Self.isAbandoned(dir), (try? FileManager.default.removeItem(at: dir)) != nil { continue }
            if Date() > deadline { throw SafariError.busy }
            usleep(100_000)
        }
        let details: NSDictionary = [
            "LockFileDate": Date(), "LockFileHostname": ProcessInfo.processInfo.hostName, "LockFileUsername": NSUserName(),
            "LockFileProcessID": Int(getpid()), "LockFileProcessName": ProcessInfo.processInfo.processName,
        ]
        do { try details.write(to: dir.appending(path: "details.plist")) } catch { release(); throw error }
    }

    func release() { try? FileManager.default.removeItem(at: dir) }

    /// Only when the owner is provably gone: same Mac, and no such process. Or when it never said who it is:
    /// it must have died right after making the folder, and nothing else would ever remove that.
    private static func isAbandoned(_ dir: URL) -> Bool {
        guard let d = NSDictionary(contentsOf: dir.appending(path: "details.plist")) else {
            let made = (try? FileManager.default.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date
            return made.map { $0.timeIntervalSinceNow < -600 } ?? false
        }
        guard let pid = d["LockFileProcessID"] as? Int, pid > 0, d["LockFileHostname"] as? String == ProcessInfo.processInfo.hostName else { return false }
        return kill(pid_t(pid), 0) != 0 && errno == ESRCH
    }
}
