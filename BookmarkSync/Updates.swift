import AppKit
import Sparkle

/// Keeps the app up to date through Sparkle, from the releases on GitHub. An update is downloaded in the
/// background and installed when the app quits. The app can run for weeks, so the menu also offers it.
/// Releases and betas have a feed each, so a fix to a release never takes a beta back to older code.
@MainActor
final class Updates: NSObject, ObservableObject {
    /// The version of an update that waits for the user or for the app to quit.
    @Published private(set) var waiting: String?
    /// An update the user put off, but that is ready and goes in when the app quits.
    private var putOff: String?
    private var controller: SPUStandardUpdaterController?

    override init() {
        super.init()
        // A debug build would replace itself with the latest release.
        #if !DEBUG
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        #endif
    }

    var isAvailable: Bool { controller != nil }

    var automatic: Bool {
        get { controller.map { $0.updater.automaticallyChecksForUpdates && $0.updater.automaticallyDownloadsUpdates } ?? false }
        set {
            objectWillChange.send()
            controller?.updater.automaticallyChecksForUpdates = newValue
            controller?.updater.automaticallyDownloadsUpdates = newValue
        }
    }

    /// Follow the builds of `main`. Turned off again, this version stays until there is a newer release.
    var beta: Bool {
        get { UserDefaults.standard.bool(forKey: "beta") }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "beta")
            if automatic { controller?.updater.checkForUpdatesInBackground() }
        }
    }

    /// Opens Sparkle's window. For an update that is already downloaded, it offers to install and relaunch.
    func check() { controller?.checkForUpdates(nil) }
}

extension Updates: SPUUpdaterDelegate {
    /// `nil` means `SUFeedURL`, the releases.
    func feedURLString(for updater: SPUUpdater) -> String? {
        beta ? Bundle.main.object(forInfoDictionaryKey: "BetaFeedURL") as? String : nil
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        waiting = item.displayVersionString
        return false // Sparkle keeps looking for newer ones.
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        putOff = choice == .dismiss && state.stage == .installing ? item.displayVersionString : nil
    }
}

/// Without these, Sparkle opens its window behind those of other apps, where nobody sees it.
extension Updates: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool { immediateFocus }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { waiting = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() {
        waiting = putOff
        putOff = nil
    }
}
