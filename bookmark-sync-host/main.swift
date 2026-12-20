// Started by Chrome. Pipes messages between the extension (stdin/stdout) and the app (socket), and
// waits quietly whenever the app isn't running.
import Foundation
import SyncCore

signal(SIGPIPE, SIG_IGN)
let lock = NSLock()
var app: Int32 = -1

Thread.detachNewThread {
    var pause: UInt32 = 1
    while true {
        guard let fd = Wire.connect(to: Paths.socket.path) else { sleep(2); continue }
        let start = ContinuousClock.now
        lock.withLock { app = fd }
        // The app may have started after the extension said hello.
        _ = Wire.writeFrame(STDOUT_FILENO, Data(#"{"type":"hello?"}"#.utf8))
        while let frame = Wire.readFrame(fd) { if !Wire.writeFrame(STDOUT_FILENO, frame) { exit(0) } }
        lock.withLock { app = -1; close(fd) }
        // Hung up on at once: the app already has another Chrome profile. Trying every second would keep
        // the app and this profile's extension busy for as long as both are open.
        pause = start.duration(to: .now) < .seconds(5) ? min(pause * 2, 16) : 1
        sleep(pause)
    }
}
while let frame = Wire.readFrame(STDIN_FILENO) {
    lock.withLock { if app >= 0 { _ = Wire.writeFrame(app, frame) } }
}
exit(0) // Chrome closed the port.
