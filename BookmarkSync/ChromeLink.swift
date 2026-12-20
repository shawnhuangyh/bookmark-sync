import Foundation
import SyncCore

struct ChromeError: LocalizedError { let errorDescription: String?; init(_ m: String) { errorDescription = m } }

/// The app's end of the connection to the Chrome extension.
final class ChromeLink: @unchecked Sendable {
    struct Snapshot: Sendable {
        var tree: FlatTree
        /// Changes whenever Chrome's bookmarks change. `nil` from an extension too old to report it.
        var stamp: String?
    }

    struct Incoming: Decodable {
        struct Tree: Decodable { var bar: [Node]; var other: [Node] }
        var type: String
        var id: Int?
        var instance: String?
        var tree: Tree?
        var stamp: String?
        var results: [OpResult]?
        /// The extension refused an `apply` because Chrome's bookmarks changed after `expect`.
        var stale: Bool?
        var error: String?
    }
    private struct Outgoing: Encodable { var type: String; var id: Int; var ops: [Op]?; var first: Bool?; var expect: String? }

    /// Called on the main queue. `nil` means disconnected.
    var onInstance: (String?) -> Void = { _ in }
    var onChanged: () -> Void = {}

    /// Guards the three below. Never held while writing: with Chrome stuck, a write blocks until the
    /// connection is dropped, and dropping it takes this lock.
    private let lock = NSLock()
    /// Writes happen here, queued under `lock`, so all of them for one connection come before its `close`.
    private let writer = DispatchQueue(label: "BookmarkSync.chrome", qos: .userInitiated)
    private var fd: Int32 = -1
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<Incoming, Error>] = [:]

    func start() throws {
        guard let server = Wire.listen(at: Paths.socket.path) else { throw ChromeError("Couldn't open the connection for the Chrome extension.") }
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(server, nil, nil)
                if c < 0 { usleep(200_000); continue }
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                guard HostCheck.allows(c) else {
                    // Usually a host still running from an older copy of the app, whose binary has
                    // since been replaced. The extension drops it, and Chrome starts the current one.
                    NSLog("Bookmark Sync: turned away a connection that isn't this app's native host")
                    _ = Wire.writeFrame(c, Data(#"{"type":"reconnect"}"#.utf8))
                    close(c)
                    continue
                }
                // One Chrome profile at a time; a second one is turned away rather than mixed in.
                let busy = lock.withLock { () -> Bool in if fd >= 0 { return true }; fd = c; return false }
                if busy { close(c); continue }
                Thread.detachNewThread { [self] in serve(c) }
            }
        }
    }

    private func serve(_ c: Int32) {
        while let frame = Wire.readFrame(c) {
            guard let m = try? JSONDecoder().decode(Incoming.self, from: frame) else { continue }
            switch m.type {
            case "hello": DispatchQueue.main.async { self.onInstance(m.instance) }
            case "changed": DispatchQueue.main.async { self.onChanged() }
            default: if let id = m.id { finish(id, .success(m)) }
            }
        }
        let orphans = lock.withLock { () -> [Int] in
            // Queued before the next connection can be accepted, so it never lands after that one's hello.
            DispatchQueue.main.async { self.onInstance(nil) }
            fd = -1
            shutdown(c, SHUT_RDWR) // Ends a write that is still blocked.
            writer.async { close(c) }
            return Array(waiting.keys)
        }
        orphans.forEach { finish($0, .failure(ChromeError("Chrome disconnected."))) }
    }

    private func finish(_ id: Int, _ r: Result<Incoming, Error>) { lock.withLock { waiting.removeValue(forKey: id) }?.resume(with: r) }

    private func request(_ type: String, ops: [Op]? = nil, first: Bool? = nil, expect: String? = nil) async throws -> Incoming {
        let reply: Incoming = try await withCheckedThrowingContinuation { k in
            let offline = ChromeError("Chrome isn't connected.")
            let (id, sent) = lock.withLock { () -> (Int, Bool) in
                nextID += 1
                waiting[nextID] = k
                let id = nextID, c = fd
                guard c >= 0, let body = try? JSONEncoder().encode(Outgoing(type: type, id: id, ops: ops, first: first, expect: expect)) else { return (id, false) }
                writer.async { if !Wire.writeFrame(c, body) { self.finish(id, .failure(offline)) } }
                return (id, true)
            }
            if !sent { return finish(id, .failure(offline)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { self.giveUp(id) }
        }
        if let e = reply.error { throw ChromeError(e) }
        return reply
    }

    /// No reply in time. Drops the connection too, as it may be stuck in the middle of a message. The host
    /// connects again by itself, and the extension says hello once it is done with what held it up.
    private func giveUp(_ id: Int) {
        let k = lock.withLock { () -> CheckedContinuation<Incoming, Error>? in
            let k = waiting.removeValue(forKey: id)
            if k != nil, fd >= 0 { shutdown(fd, SHUT_RDWR) } // `serve` sees the end and cleans up.
            return k
        }
        k?.resume(throwing: ChromeError("Chrome didn't respond."))
    }

    /// Has Chrome read the extension's files again. It disconnects, then connects with the new code.
    func reloadExtension(ifNotSent: @escaping @Sendable () -> Void) {
        lock.withLock {
            let c = fd
            writer.async { if c < 0 || !Wire.writeFrame(c, Data(#"{"type":"reload"}"#.utf8)) { ifNotSent() } }
        }
    }

    func tree() async throws -> Snapshot {
        let reply = try await request("getTree")
        guard let t = reply.tree else { throw ChromeError("Chrome sent an unexpected reply.") }
        return Snapshot(tree: FlatTree(bar: t.bar, other: t.other), stamp: reply.stamp)
    }

    /// Never throws: anything not confirmed counts as failed, and the next sync retries it. The first
    /// batch carries `stamp`, and the extension refuses it if Chrome's bookmarks changed since: then
    /// nothing is applied and `stale` is true, so a sync never writes over an edit it didn't see.
    /// After a batch that isn't confirmed, no more are sent: they build on it, they carry no stamp, and
    /// by then another Chrome profile, with its own IDs, could be on the other end.
    func apply(_ ops: [Op], expecting stamp: String?) async -> (results: [OpResult], stale: Bool) {
        var results: [OpResult] = [], batch: [Op] = [], size = 0, first = true, stale = false
        var stopped: String?              // Why the rest isn't sent.
        var skipped: [String: String?] = [:] // An item never sent -> what it would have followed.
        let encoder = JSONEncoder()
        func flush() async {
            guard !batch.isEmpty else { return }
            let sent = batch
            batch = []; size = 0
            if stopped == nil {
                do {
                    let reply = try await request("apply", ops: sent, first: first, expect: first ? stamp : nil)
                    first = false
                    if reply.stale == true {
                        stale = true
                        stopped = "Chrome changed during the sync. Trying again."
                    } else if let r = reply.results, r.count == sent.count {
                        results += r
                        return
                    } else {
                        stopped = "Chrome sent an unexpected reply."
                    }
                } catch { stopped = error.localizedDescription }
            }
            let why = stopped ?? ""
            results += sent.map { _ in .failed(why) }
        }
        for var op in ops {
            while let a = op.after, let before = skipped[a] { op.after = before }
            // Chrome drops messages over 1 MB.
            let n = (try? encoder.encode(op).count) ?? 0
            if n > 800_000 { await flush(); if op.verb == .create { skipped[op.ref] = .some(op.after) }; results.append(.failed("too large for Chrome", permanent: true)); continue }
            if size + n > 800_000 || batch.count == 200 { await flush() }
            batch.append(op); size += n
        }
        await flush()
        return (results, stale)
    }
}
