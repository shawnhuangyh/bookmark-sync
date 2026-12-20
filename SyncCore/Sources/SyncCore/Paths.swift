import Foundation

public enum Paths {
    public static let extensionID = "lnnffahnnedpjneijghapibdjbfjlhlj"
    public static let hostName = "moe.shawn.bookmarksync"
    /// Tests point this at a throwaway folder so nothing touches real bookmarks.
    public static let sandboxHome = ProcessInfo.processInfo.environment["BOOKMARKSYNC_HOME"]
    public static var home: URL { sandboxHome.map { URL(filePath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser }
    private static var library: URL { home.appending(path: "Library/Application Support") }
    public static var support: URL { library.appending(path: "BookmarkSync") }
    public static var socket: URL { support.appending(path: "sync.sock") }
    public static var baseline: URL { support.appending(path: "baseline.json") }
    public static var extensionFolder: URL { support.appending(path: "Extension") }
    /// There while Chrome may still run older files than those in `extensionFolder`.
    public static var extensionChanged: URL { support.appending(path: "extension-changed") }
    public static var backups: URL { support.appending(path: "Backups") }
    public static var history: URL { support.appending(path: "History") }
    public static var chrome: URL { library.appending(path: "Google/Chrome") }
    public static var hostManifest: URL { chrome.appending(path: "NativeMessagingHosts/\(hostName).json") }
}
