import AppKit
import SyncCore
import UserNotifications

/// Safari's sync agent uploads journaled edits only when Safari asks it to, and it turns away requests
/// from other apps ("Missing entitlement"). So while edits wait in the journal and Safari is closed,
/// open Safari hidden and quit it again once the journal is empty. Then say what reached iCloud.
@MainActor
final class ICloudUploader {
    struct Change { var verb: Op.Verb; var title: String? }

    /// How far edits written to Safari have got on their way to iCloud.
    enum State: Equatable {
        /// Safari doesn't keep its bookmarks in iCloud.
        case off
        case upToDate
        case uploading(Int)
        /// Waiting for Safari to upload them, or until `retry` after a failed attempt.
        case waiting(Int, retry: Date?)
    }

    var onState: @MainActor (State) -> Void = { _ in }
    /// Asks for another look at the journal.
    var recheck: @MainActor () -> Void = {}

    private nonisolated static let safari = "com.apple.Safari"
    private static let patience: Duration = .seconds(120)

    private var order: [String] = []
    private var waiting: [String: Change] = [:]
    private var launched: NSRunningApplication?
    private var launching = false
    /// The user has switched to the Safari this app opened, so it's theirs now.
    private var used = false
    private var failures = 0
    /// Set after a failed attempt, until it's time for the next.
    private var retryAt: Date?
    /// Journaled edits, as of the last `check`.
    private var pending: Int?
    private var deadline: Task<Void, Never>?
    private var cooling: Task<Void, Never>?

    init() {
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationPresenter.shared
        center.requestAuthorization(options: [.alert]) { _, _ in }
        // Safari may quit with edits still waiting, for example if it was open but never uploaded them.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.bundleIdentifier == Self.safari else { return }
            MainActor.assumeIsolated { self?.safariQuit(app) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.safari else { return }
            MainActor.assumeIsolated { self?.used = true }
        }
    }

    /// Records an edit just written to Safari, to report once iCloud has it. `id` is Safari's ID for
    /// the bookmark, so several edits to one bookmark are reported as one.
    func wrote(_ id: String, _ verb: Op.Verb, title: String?) {
        guard var c = waiting[id] else {
            order.append(id)
            waiting[id] = Change(verb: verb, title: title)
            return
        }
        if c.verb == .create, verb == .delete { // Never reached iCloud, so there's nothing to report.
            waiting[id] = nil
            order.removeAll { $0 == id }
            return
        }
        if c.verb != .create { c.verb = verb }
        c.title = title ?? c.title
        waiting[id] = c
    }

    /// Called with each new snapshot. `pending` counts journaled edits; `nil` means Safari doesn't use
    /// iCloud. While syncing is paused, `mayOpen` is false: no new Safari, but one already open is seen through.
    func check(pending: Int?, mayOpen: Bool) {
        self.pending = Paths.sandboxHome == nil ? pending : nil
        defer { report() }
        guard let pending = self.pending, pending > 0 else {
            finish()
            cooling?.cancel()
            retryAt = nil
            failures = 0
            let done = order.compactMap { waiting[$0] }
            order = []; waiting = [:]
            if self.pending == 0, !done.isEmpty { notify(done) }
            return
        }
        guard mayOpen, launched == nil, !launching, retryAt == nil,
              NSRunningApplication.runningApplications(withBundleIdentifier: Self.safari).isEmpty,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.safari) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        launching = true
        used = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, _ in
            Task { @MainActor in self?.didLaunch(app) }
        }
    }

    private func report() {
        switch pending {
        case nil: onState(.off)
        case 0: onState(.upToDate)
        case let n?: onState(launching || launched != nil ? .uploading(n) : .waiting(n, retry: retryAt))
        }
    }

    private func didLaunch(_ app: NSRunningApplication?) {
        launching = false
        guard let app else {
            coolDown()
            return
        }
        launched = app
        recheck() // The journal may have emptied while Safari was opening.
        deadline = Task { [weak self] in
            try? await Task.sleep(for: Self.patience)
            guard let self, !Task.isCancelled, self.launched != nil else { return }
            self.finish()
            self.coolDown()
        }
    }

    private func safariQuit(_ app: NSRunningApplication) {
        if app == launched {
            finish()
            // Not by the user, so it may have crashed. Opening it again right away could go on forever.
            if !used { coolDown() }
        }
        recheck()
    }

    /// Quits Safari if this app opened it and nobody has started using it since.
    private func finish() {
        deadline?.cancel()
        deadline = nil
        guard let app = launched else { return }
        launched = nil
        if !used, !app.isTerminated, app.isHidden, !app.isActive { app.terminate() }
    }

    /// Waits 10 minutes after a failed attempt, doubling each time up to 6 hours, so an upload that
    /// keeps failing doesn't keep opening Safari.
    private func coolDown() {
        let wait = min(600.0 * pow(2, Double(failures)), 6 * 3600)
        failures += 1
        retryAt = Date(timeIntervalSinceNow: wait)
        report()
        cooling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.retryAt = nil
            self.recheck()
        }
    }

    private func notify(_ changes: [Change]) {
        let content = UNMutableNotificationContent()
        content.title = "Synced to iCloud"
        content.body = Self.describe(changes)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    static func describe(_ changes: [Change]) -> String {
        let verbs: [(Op.Verb, String, String)] = [(.create, "Added", "added"), (.update, "Edited", "edited"), (.move, "Moved", "moved"), (.delete, "Deleted", "deleted")]
        let titles = changes.compactMap(\.title).filter { !$0.isEmpty }
        if Set(changes.map(\.verb)).count == 1, !titles.isEmpty, let word = verbs.first(where: { $0.0 == changes[0].verb })?.1 {
            let shown = titles.prefix(2).map { "“\($0)”" }.joined(separator: ", ")
            let more = changes.count - min(titles.count, 2)
            return "\(word) \(shown)" + (more > 0 ? " and \(more) more" : "")
        }
        let counts = verbs.compactMap { verb, _, word in
            let n = changes.lazy.filter { $0.verb == verb }.count
            return n > 0 ? "\(n) \(word)" : nil
        }
        return "\(changes.count) \(changes.count == 1 ? "change" : "changes") from Chrome: " + counts.joined(separator: ", ")
    }
}

/// Shows banners even while the app's window is in front.
private final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
