import Foundation

/// Chrome's native-messaging framing (4-byte length, then JSON), used on the app's socket as well so
/// the host can be a plain pipe.
public enum Wire {
    public static func connect(to path: String) -> Int32? {
        withAddress(path) { fd, addr, len in Darwin.connect(fd, addr, len) == 0 }
    }

    public static func listen(at path: String) -> Int32? {
        unlink(path)
        return withAddress(path) { fd, addr, len in Darwin.bind(fd, addr, len) == 0 && chmod(path, 0o600) == 0 && Darwin.listen(fd, 4) == 0 }
    }

    private static func withAddress(_ path: String, _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Int32? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if !ok { close(fd); return nil }
        return fd
    }

    public static func readFrame(_ fd: Int32) -> Data? {
        guard let head = readExactly(fd, 4) else { return nil }
        let n = head.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        return n <= 64 << 20 ? readExactly(fd, n) : nil
    }

    public static func writeFrame(_ fd: Int32, _ body: Data) -> Bool {
        var n = UInt32(body.count).littleEndian
        return writeAll(fd, Data(bytes: &n, count: 4) + body)
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data(count: count), got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            got += n
        }
        return out
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { p in
            var sent = 0
            while sent < p.count {
                let n = write(fd, p.baseAddress! + sent, p.count - sent)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}
