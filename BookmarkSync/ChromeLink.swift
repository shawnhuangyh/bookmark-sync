import Foundation
import SyncCore

struct ChromeError: LocalizedError { let errorDescription: String?; init(_ m: String) { errorDescription = m } }

/// The app's end of the connection to the Chrome extension.
final class ChromeLink: @unchecked Sendable {
    struct Incoming: Decodable {
        struct Tree: Decodable { var bar: [Node]; var other: [Node] }
        var type: String
        var id: Int?
        var instance: String?
        var tree: Tree?
        var results: [OpResult]?
        var error: String?
    }
    private struct Outgoing: Encodable { var type: String; var id: Int; var ops: [Op]?; var first: Bool? }

    /// Called on the main queue. `nil` means disconnected.
    var onInstance: (String?) -> Void = { _ in }
    var onChanged: () -> Void = {}

    private let lock = NSLock()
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
        let orphans = lock.withLock { () -> [Int] in fd = -1; close(c); return Array(waiting.keys) }
        orphans.forEach { finish($0, .failure(ChromeError("Chrome disconnected."))) }
        DispatchQueue.main.async { self.onInstance(nil) }
    }

    private func finish(_ id: Int, _ r: Result<Incoming, Error>) { lock.withLock { waiting.removeValue(forKey: id) }?.resume(with: r) }

    private func request(_ type: String, ops: [Op]? = nil, first: Bool? = nil) async throws -> Incoming {
        let reply: Incoming = try await withCheckedThrowingContinuation { k in
            let (id, ok) = lock.withLock { () -> (Int, Bool) in
                nextID += 1
                waiting[nextID] = k
                guard fd >= 0, let body = try? JSONEncoder().encode(Outgoing(type: type, id: nextID, ops: ops, first: first)) else { return (nextID, false) }
                return (nextID, Wire.writeFrame(fd, body))
            }
            if !ok { finish(id, .failure(ChromeError("Chrome isn't connected."))) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { self.finish(id, .failure(ChromeError("Chrome didn't respond."))) }
        }
        if let e = reply.error { throw ChromeError(e) }
        return reply
    }

    func tree() async throws -> FlatTree {
        guard let t = try await request("getTree").tree else { throw ChromeError("Chrome sent an unexpected reply.") }
        return FlatTree(bar: t.bar, other: t.other)
    }

    /// Never throws: anything not confirmed counts as failed, and the next sync retries it.
    func apply(_ ops: [Op]) async -> [OpResult] {
        var results: [OpResult] = [], batch: [Op] = [], size = 0, first = true
        func flush() async {
            guard !batch.isEmpty else { return }
            let sent = batch
            batch = []; size = 0
            do {
                let r = try await request("apply", ops: sent, first: first).results ?? []
                results += r.count == sent.count ? r : sent.map { _ in .failed("Chrome sent an unexpected reply.") }
            } catch { results += sent.map { _ in .failed(error.localizedDescription) } }
            first = false
        }
        for op in ops {
            // Chrome drops messages over 1 MB.
            let n = (try? JSONEncoder().encode(op).count) ?? 0
            if n > 800_000 { await flush(); results.append(.failed("too large for Chrome", permanent: true)); continue }
            if size + n > 800_000 || batch.count == 200 { await flush() }
            batch.append(op); size += n
        }
        await flush()
        return results
    }
}
