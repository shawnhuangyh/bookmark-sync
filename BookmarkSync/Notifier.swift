import AppKit
import Combine
import SyncCore
import UserNotifications

/// Says so when syncing has stopped until the user does something: the icon in the menu bar is easy to miss.
/// Once for each time, and taken back when it's over. Also shows the app's other notifications
/// (`ICloudUploader`), and opens the window when one is clicked.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private static let id = "status"

    private let sync: SyncController
    private let window: MainWindow
    private var observation: AnyCancellable?
    /// What is waiting to be said, or has been.
    private var reason: String?
    private var due: Task<Void, Never>?

    init(sync: SyncController, window: MainWindow) {
        self.sync = sync
        self.window = window
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert]) { _, _ in }
        // From an earlier launch. If it's still so, it is said again.
        center.removeDeliveredNotifications(withIdentifiers: [Self.id])
        // `objectWillChange` fires before the change lands, so look on the next turn of the run loop.
        observation = sync.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    private func refresh() {
        // Each new try passes through these, and most end where they began.
        if sync.status == .syncing || sync.status == .starting { return }
        let look = StatusLook(sync)
        var now: String?, delay = 10.0
        if sync.isSetUp, let action = look.action {
            now = action
        } else if case .problem = sync.status {
            now = look.title
            delay = 600 // Most go away by themselves after a few more tries.
        }
        guard now != reason else { return }
        reason = now
        due?.cancel()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.id])
        guard now != nil else { return }
        due = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay), clock: .suspending)
            if !Task.isCancelled { self?.post() }
        }
    }

    private func post() {
        guard !window.isInFront else { return } // It's being read there.
        let look = StatusLook(sync), content = UNMutableNotificationContent()
        content.title = look.title
        content.body = look.detail ?? ""
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.id, content: content, trigger: nil))
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Banners also while the app's window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.window.show(.overview) } }
        completionHandler()
    }
}
