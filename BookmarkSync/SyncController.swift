import AppKit
import ServiceManagement
import SyncCore

@MainActor
final class SyncController: ObservableObject {
    enum Status: Equatable {
        case starting, needsAccess, waitingForChrome, syncing, upToDate, paused
        /// Chrome is being edited, and its changes wait until that stops. Or until `rest`, if that is set.
        case collecting
        case needsFirstSync([FirstSync: Preview])
        /// `missing` are the bookmarks that disappeared from this browser and are still in the other.
        case needsApproval(from: Side, missing: [SyncRecord.Item])
        case problem(String)
    }
    /// What a first sync would do to each browser (indexed by `Side.rawValue`).
    struct Preview: Equatable, Sendable {
        let counts: [[Op.Verb: Int]]

        init(_ plan: MergePlan) {
            counts = Side.allCases.map { s in Dictionary(uniqueKeysWithValues: [Op.Verb.create, .update, .move, .delete].map { ($0, plan.count($0, on: s)) }) }
        }
    }

    @Published private(set) var status = Status.starting
    @Published private(set) var lastSync: Date?
    /// Bookmarks in each browser when last read (indexed by `Side.rawValue`).
    @Published private(set) var counts: [Int?] = [nil, nil]
    /// Bookmarks each browser wouldn't take, so they are only in the other.
    @Published private(set) var refused = [0, 0]
    /// Bookmarks that are in a browser twice, side by side, and only once in the other (`Merger.findTwins`).
    @Published private(set) var copies = [0, 0]
    /// No sync before then, unless the user asks. See `takeBreak`.
    @Published private(set) var rest: Date?
    /// Chrome is open, but its extension hasn't connected, and isn't going to by itself.
    @Published private(set) var extensionMissing = false
    @Published private(set) var iCloud = ICloudUploader.State.off
    @Published private(set) var loginItemError: String?
    @Published var paused = UserDefaults.standard.bool(forKey: "paused") {
        didSet { UserDefaults.standard.set(paused, forKey: "paused"); syncNow() }
    }
    /// How many seconds Chrome must go without an edit before its changes sync. 0 doesn't wait.
    @Published var quiet = UserDefaults.standard.object(forKey: "quiet") == nil ? 60 : max(0, UserDefaults.standard.integer(forKey: "quiet")) {
        didSet { UserDefaults.standard.set(quiet, forKey: "quiet"); settle() }
    }

    let history = HistoryStore()
    private let safari = SafariStore()
    private let chrome = ChromeLink()
    private let uploader: ICloudUploader
    /// The connected Chrome profile.
    @Published private var instance: String?
    private var baseline: Baseline?
    private var running = false, again = false
    /// A choice the user made while a run was going, for the next one.
    private var requested: MergeOptions?
    /// The user asked for a sync while a run was going, so the next one doesn't wait for edits in Chrome to stop.
    private var asked = false
    /// Deletions on each side (indexed by `Side.rawValue`) that the user approved or that were tried
    /// and failed. Up to this many are made without asking again.
    private var approved = [0, 0]
    private var scheduled: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    /// Edits made in Chrome that no sync has read yet: when the first and the latest were reported.
    private var edits: (first: ContinuousClock.Instant, last: ContinuousClock.Instant)?
    private var settling: Task<Void, Never>?
    /// Until then, changes in Chrome are taken for what a sync wrote there.
    private var echoUntil = ContinuousClock.now
    private var failures = 0
    /// When changes were synced lately, while there were second copies. See `takeBreak`.
    private var busy: [ContinuousClock.Instant] = []
    /// Since when Chrome has been open without its extension.
    private var alone: SuspendingClock.Instant?
    private var safariStamp: Date?
    private var poll: Timer?

    var chromeConnected: Bool { instance != nil }
    /// A first sync has been done, if not necessarily with the Chrome profile connected now.
    var isSetUp: Bool { baseline != nil }
    /// A first sync has been done with the Chrome profile connected now.
    private var isPaired: Bool { instance != nil && baseline?.chromeInstance == instance }
    /// Whether asking for a sync now would do anything. The other states wait for the user or for Chrome.
    var canSyncNow: Bool {
        switch status {
        case .upToDate, .collecting, .problem: !paused
        default: false
        }
    }

    init() {
        uploader = ICloudUploader()
        uploader.onState = { [weak self] in self?.iCloud = $0 }
        uploader.recheck = { [weak self] in self?.syncSoon(after: 0) }
        do {
            try Self.makeBackupsFolder()
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Paths.support.path)
            baseline = (try? Data(contentsOf: Paths.baseline)).flatMap { try? JSONDecoder().decode(Baseline.self, from: $0) }
            chrome.onInstance = { [weak self] i in MainActor.assumeIsolated { self?.connected(i) } }
            chrome.onChanged = { [weak self] in MainActor.assumeIsolated { self?.chromeEdited() } }
            try installChromeSupport()
            try chrome.start()
        } catch {
            status = .problem(error.localizedDescription)
            return
        }
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkSafari(); self?.checkChrome() } }
        poll?.tolerance = 1
        syncSoon(after: 0)
    }

    private func connected(_ instance: String?) {
        self.instance = instance
        failures = 0
        checkChrome()
        // Once only, so an extension that can't do it (older than 1.0.2) still syncs.
        if instance != nil, (try? FileManager.default.removeItem(at: Paths.extensionChanged)) != nil {
            chrome.reloadExtension { try? Data().write(to: Paths.extensionChanged) }
        }
        syncSoon(after: 0.5)
    }

    private func checkSafari() {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: safari.url.path))?[.modificationDate] as? Date
        if stamp != safariStamp || status == .needsAccess { safariStamp = stamp; syncSoon(after: 1) }
    }

    /// The extension connects within a minute of Chrome opening: it tries every 30 s, and the host waits up
    /// to 16 s when it was turned away. Without a window, Chrome may not have its extensions running at all.
    private func checkChrome() {
        guard instance == nil, isSetUp, let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first else {
            alone = nil
            if extensionMissing { extensionMissing = false }
            return
        }
        let since = alone ?? .now
        alone = since
        guard !extensionMissing, since.duration(to: .now) > .seconds(90) else { return }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        let open = windows.contains { w in
            guard w[kCGWindowOwnerPID] as? pid_t == app.processIdentifier, w[kCGWindowLayer] as? Int == 0,
                  let bounds = w[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            return frame.width > 300 && frame.height > 200
        }
        if open { extensionMissing = true }
    }

    /// With this app on two Macs, each can go on answering what the other one did, as both sync before the
    /// clouds have carried it over. So after many runs in a row, wait for a time the other Mac won't.
    private func takeBreak() {
        busy = busy.filter { $0.duration(to: .now) < .seconds(900) } + [.now]
        guard busy.count >= 8 else { return }
        let seconds = Double.random(in: 30...300)
        rest = Date(timeIntervalSinceNow: seconds)
        retrySoon(after: seconds)
    }

    /// How long edits in Chrome wait at most, if they don't stop.
    private static let patience: Duration = .seconds(600)
    /// When the edits in Chrome may sync.
    private var settled: ContinuousClock.Instant? { edits.map { min($0.last + .seconds(quiet), $0.first + Self.patience) } }

    /// Someone tidying up in Chrome makes one edit every few seconds. Synced one by one, each would open
    /// Safari for an upload of its own, and fill the history and the backups. So wait for the last one.
    private func chromeEdited() {
        let now = ContinuousClock.now
        // Nothing is written before the first sync, so its previews can follow along.
        guard now >= echoUntil, isPaired, quiet > 0 else { return syncSoon(after: 0.3) }
        edits = (edits?.first ?? now, now)
        if status == .upToDate { status = .collecting }
        settle()
    }

    /// Syncs once the edits in Chrome have waited long enough.
    private func settle() {
        settling?.cancel()
        settling = Task {
            guard let settled else { return }
            try? await Task.sleep(until: settled, clock: .continuous)
            if !Task.isCancelled { syncSoon(after: 0) }
        }
    }

    /// For when the user asks: doesn't wait for edits in Chrome to stop.
    func syncNow(_ choice: MergeOptions? = nil) {
        settling?.cancel()
        edits = nil
        busy = []
        Task { await sync(choice, asked: true) }
    }

    /// Waits for things to settle, since iCloud and Chrome Sync often deliver changes in bursts.
    func syncSoon(after delay: Double) {
        scheduled?.cancel()
        scheduled = Task {
            try? await Task.sleep(for: .seconds(delay))
            // In a task of its own: the next call cancels this one, which must not reach a run in progress.
            if !Task.isCancelled { Task { await sync() } }
        }
    }

    /// Looks again later, without putting off a sync that is due sooner.
    private func retrySoon(after delay: Double) {
        retry?.cancel()
        retry = Task { try? await Task.sleep(for: .seconds(delay)); if !Task.isCancelled { syncSoon(after: 0) } }
    }

    func firstSync(_ mode: FirstSync) { syncNow(.init(firstSync: mode)) }
    func restoreDeleted() { syncNow(.init(restoreDeletions: true)) }
    func undo(_ what: Undo) { syncNow(.init(undo: [what])) }
    /// What `undo` would do. Nothing for a Chrome profile that isn't the one synced last.
    func outcome(of what: Undo) async -> Undo.Outcome? {
        guard isPaired, let now = baseline else { return nil }
        return try? await Self.offMain { what.outcome(on: now) }
    }
    /// `side` is the browser they disappeared from. If more are gone by now, it asks again.
    func approveDeletions(from side: Side, count: Int) {
        approved[side.other.rawValue] = count
        syncNow()
    }

    private func sync(_ choice: MergeOptions? = nil, asked: Bool = false) async {
        var choice = choice
        // Things to take back add up, as the user can go down a list quicker than it syncs. Otherwise the latest counts.
        if let undo = choice?.undo, !undo.isEmpty, let requested { choice = requested; choice!.undo += undo }
        if running {
            again = true
            requested = choice ?? requested
            self.asked = self.asked || asked
            return
        }
        let options = choice ?? requested ?? .init(), waits = !(asked || self.asked)
        requested = nil
        self.asked = false
        running = true
        retry?.cancel()
        defer { running = false; if again { again = false; syncSoon(after: 0.5) } }
        do {
            for attempt in 1...4 {
                do { try await cycle(options, waits: waits); return } catch SafariError.changedUnderneath where attempt < 4 { try await Task.sleep(for: .seconds(1)) }
            }
        } catch SafariError.noAccess {
            status = .needsAccess
        } catch is ChromeError where instance == nil {
            status = .waitingForChrome
        } catch {
            status = .problem(error.localizedDescription)
            retrySoon(after: backOff(from: 15))
        }
    }

    /// Doubling up to an hour, so something that never works doesn't run all day.
    private func backOff(from first: Double) -> Double {
        defer { failures += 1 }
        return min(first * pow(2, Double(failures)), 3600)
    }

    /// `waits`: leaves edits in Chrome for later until they stop.
    private func cycle(_ options: MergeOptions, waits: Bool) async throws {
        let safari = self.safari
        let s = try await Self.offMain { try safari.snapshot() }
        counts[0] = s.tree.bookmarkCount
        uploader.check(pending: s.pendingUploads, mayOpen: !paused)
        guard !paused else { status = .paused; return }
        guard let instance else { status = .waitingForChrome; return }
        // Checked here, as syncs for other reasons must wait too. One follows each upload, which rewrites
        // Safari's file, and it would take along half of what is being tidied up.
        if let until = rest, !waits || until < .now { rest = nil }
        if waits, isPaired, rest != nil || (settled ?? .now) > .now {
            switch status {
            case .needsApproval, .problem: break // Still true, and more useful to know.
            default: status = .collecting
            }
            if let rest { retrySoon(after: rest.timeIntervalSinceNow) } // This run has cancelled the last one.
            return
        }
        edits = nil // Before reading: an edit made during the read may not be in it.
        let c = try await chrome.tree()
        // Another profile connected meanwhile: that tree isn't the one `instance` has a baseline for.
        guard self.instance == instance else { again = true; return }
        counts[1] = c.tree.bookmarkCount

        // A different Chrome profile has unrelated IDs, so it needs its own first sync.
        var options = options
        let known = baseline?.chromeInstance == instance ? baseline : nil
        if known == nil, options.firstSync == nil {
            if Paths.sandboxHome != nil, let m = ProcessInfo.processInfo.environment["BOOKMARKSYNC_FIRST_SYNC"].flatMap(FirstSync.init) { options = .init(firstSync: m) } else {
                status = .needsFirstSync(try await Self.offMain {
                    Dictionary(uniqueKeysWithValues: FirstSync.allCases.map { mode in
                        (mode, Preview(Merger.merge(base: Baseline(), safari: s.tree, chrome: c.tree, options: .init(firstSync: mode))))
                    })
                })
                return
            }
        }
        if known != nil, options.firstSync != nil { options = .init() }

        let base = known ?? Baseline(), chosen = options
        let plan = try await Self.offMain { Merger.merge(base: base, safari: s.tree, chrome: c.tree, options: chosen) }
        if known != nil {
            // Signing out of iCloud or Chrome can look like "everything was deleted". Ask first.
            for side in Side.allCases {
                let trees = side == .safari ? (here: s.tree, there: c.tree) : (here: c.tree, there: s.tree)
                let gone = plan.deletions(on: side), n = gone.count, emptied = n > 1 && trees.there.bookmarkCount == 0
                if n > max(10, trees.here.bookmarkCount / 5) || emptied, n > approved[side.rawValue] {
                    let missing = gone.map { op in
                        SyncRecord.Item(title: trees.here.nodes[op.ref]?.title ?? "", url: trees.here.nodes[op.ref]?.url)
                    }
                    status = .needsApproval(from: side.other, missing: missing.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
                    return
                }
            }
        }

        var results: [[OpResult]] = [[], []]
        var chromeChanged = false
        if !plan.isEmpty {
            status = .syncing
            try await Self.offMain { try Self.backUpChrome(c.tree) }
            results[0] = try await Self.offMain { try safari.apply(plan.ops[0], expecting: s.fingerprint, backup: Self.backUpSafari) }
            if s.pendingUploads != nil {
                for (op, r) in zip(plan.ops[0], results[0]) where r.ok { uploader.wrote(r.id ?? op.ref, op.verb, title: op.title ?? s.tree.nodes[op.ref]?.title) }
            }
            if !plan.ops[1].isEmpty {
                // Saved as if Chrome did nothing, before it's asked to: if the app quits half-way, the next
                // launch still finishes the job, and doesn't take what's missing in Chrome for deletions.
                let done = results
                baseline = try await Self.offMain {
                    let unfinished = Merger.nextBaseline(plan: plan, results: done, chromeInstance: instance)
                    try Self.save(unfinished)
                    return unfinished
                }
            }
            if self.instance == instance {
                let writes = !plan.ops[1].isEmpty
                if writes { echoUntil = .now + .seconds(3600) }
                (results[1], chromeChanged) = await chrome.apply(plan.ops[1], expecting: c.stamp)
                // The extension reports changes a moment late. If it refused, they are someone else's.
                if writes { echoUntil = .now + .seconds(chromeChanged ? 0 : 3) }
            } else {
                // Gone, or another profile by now, which must not get edits meant for this one. An
                // extension too old for stamps couldn't tell.
                results[1] = plan.ops[1].map { _ in .failed("Chrome disconnected.") }
                chromeChanged = true
            }
            // Refused by Chrome with nothing for Safari, the run changed nothing: the retry is the history.
            if !chromeChanged || !plan.ops[0].isEmpty {
                let done = results
                let record = try await Self.offMain { SyncRecord(plan: plan, safari: s.tree, chrome: c.tree, results: done, firstSync: chosen.firstSync) }
                history.add(record)
            }
            for s in 0...1 {
                for (op, r) in zip(plan.ops[s], results[s]) where r.ok && op.kind == .bookmark {
                    if op.verb == .create { counts[s]? += 1 } else if op.verb == .delete { counts[s]? -= 1 }
                }
            }
        }
        let done = results, saved = baseline
        let next = try await Self.offMain {
            let next = Merger.nextBaseline(plan: plan, results: done, chromeInstance: instance)
            if next != saved { try Self.save(next) }
            return next
        }
        baseline = next
        approved = (0...1).map { s in zip(plan.ops[s], results[s]).filter { $0.verb == .delete && $0.kind == .bookmark && !$1.ok }.count }
        refused = (0...1).map { s in next.entries.values.lazy.filter { $0.sides[s] == nil }.count }
        copies = plan.duplicates
        lastSync = Date()
        let failed = results.joined().filter { !$0.ok && $0.permanent != true }
        if chromeChanged {
            retrySoon(after: 1) // Chrome changed while this ran, so its ops waited. Look again, still "syncing".
        } else if let f = failed.first {
            status = .problem("\(failed.count == 1 ? "1 change" : "\(failed.count) changes") couldn't be made, and will be tried again: \(f.error ?? "unknown")")
            retrySoon(after: backOff(from: 30))
        } else {
            status = edits == nil ? .upToDate : .collecting
            failures = 0
            if !plan.isEmpty, copies != [0, 0] { takeBreak() }
        }
    }

    /// Parsing, merging and writing a big library takes a while. Off the main thread, the menu stays
    /// responsive meanwhile; `running` keeps cycles from overlapping.
    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    private nonisolated static func save(_ baseline: Baseline) throws {
        try JSONEncoder().encode(baseline).write(to: Paths.baseline, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.baseline.path)
    }

    // MARK: - Backups

    private nonisolated static let stampFormat = Date.VerbatimFormatStyle(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits).\(secondFraction: .fractional(3))", timeZone: .current, calendar: Calendar(identifier: .gregorian))

    private nonisolated static func makeBackupsFolder() throws {
        try FileManager.default.createDirectory(at: Paths.backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private nonisolated static func backUpSafari(_ data: Data) throws { try saveBackup(data, "Safari", "plist") }
    /// A bookmarks HTML file, which Chrome (and Safari) can import to restore it.
    private nonisolated static func backUpChrome(_ tree: FlatTree) throws {
        try saveBackup(Data(BookmarkHTML.render(tree, barTitle: "Bookmarks Bar").utf8), "Chrome", "html")
    }

    /// Keeps the first backup ever made, plus the latest 50 of each kind. Skips one identical to the
    /// latest, so a sync that keeps failing doesn't push out the older ones.
    private nonisolated static func saveBackup(_ data: Data, _ name: String, _ ext: String) throws {
        let fm = FileManager.default
        try makeBackupsFolder() // The user may have deleted it.
        let files = try fm.contentsOfDirectory(at: Paths.backups, includingPropertiesForKeys: [.contentModificationDateKey])
        let original = files.first { $0.lastPathComponent.hasPrefix("\(name) original.") }, first = original == nil
        // Not by name: that has the local time, which goes back when clocks change or the Mac travels west.
        let dated = files.filter { $0.lastPathComponent.hasPrefix(name + " 2") }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
            .sorted { $0.1 < $1.1 }.map(\.0)
        if let last = dated.last ?? original, (try? Data(contentsOf: last)) == data { return }
        let url = Paths.backups.appending(path: first ? "\(name) original.\(ext)" : "\(name) \(Date().formatted(stampFormat)).\(ext)")
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for f in dated.dropLast(first ? 50 : 49) { try? fm.removeItem(at: f) }
    }

    // MARK: - Setup

    /// Registers the native host with Chrome and puts the extension somewhere Chrome can load it from.
    private func installChromeSupport() throws {
        let fm = FileManager.default
        guard let host = Bundle.main.url(forAuxiliaryExecutable: "bookmark-sync-host"), let source = Bundle.main.url(forResource: "Extension", withExtension: nil) else {
            throw ChromeError("Part of the app is missing. Install Bookmark Sync again.")
        }
        try fm.createDirectory(at: Paths.extensionFolder, withIntermediateDirectories: true)
        let files = try fm.contentsOfDirectory(atPath: source.path), installed = fm.fileExists(atPath: Paths.extensionFolder.appending(path: "manifest.json").path)
        // By content: a beta can change the extension without a new version.
        if installed, files.contains(where: { !fm.contentsEqual(atPath: source.appending(path: $0).path, andPath: Paths.extensionFolder.appending(path: $0).path) }) {
            try Data().write(to: Paths.extensionChanged)
        }
        for f in files { try Data(contentsOf: source.appending(path: f)).write(to: Paths.extensionFolder.appending(path: f), options: .atomic) }
        try fm.createDirectory(at: Paths.hostManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let manifest: [String: Any] = ["name": Paths.hostName, "description": "Bookmark Sync", "path": host.path, "type": "stdio", "allowed_origins": ["chrome-extension://\(Paths.extensionID)/"]]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: Paths.hostManifest, options: .atomic)
    }

    func openAccessSettings() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
    func revealExtension() { NSWorkspace.shared.activateFileViewerSelecting([Paths.extensionFolder]) }
    func openChrome() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
    func openBackups() { try? Self.makeBackupsFolder(); NSWorkspace.shared.open(Paths.backups) }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            loginItemError = nil
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { loginItemError = error.localizedDescription }
        }
    }
}
