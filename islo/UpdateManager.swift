import AppKit
import Combine
import Sparkle

/// Owns Sparkle's updater for the lifetime of the application and exposes only
/// the user-facing controls islo needs.
@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published private(set) var canCheckForUpdates = false
    /// Looks for new versions by itself and says when there is one.
    @Published private(set) var automaticChecksEnabled = true
    /// Also downloads and installs them without asking.
    @Published private(set) var automaticUpdatesEnabled = false
    /// A version found by a scheduled check that hasn't been looked at yet;
    /// the menu and Settings show it until then.
    @Published private(set) var availableVersion: String?
    /// Every day's check that finds one says so again.
    let announcements = PassthroughSubject<String, Never>()

    private let updaterController: SPUStandardUpdaterController
    private let reminder = GentleReminder()
    private let quietChecks = QuietChecks()

    private init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: quietChecks,
            userDriverDelegate: reminder
        )
        let found: (String) -> Void = { [weak self] version in
            self?.availableVersion = version
            self?.announcements.send(version)
        }
        reminder.onFound = found
        quietChecks.onFound = found
        quietChecks.onNoneFound = { [weak self] in self?.availableVersion = nil }
        reminder.onSeen = { [weak self] in self?.availableVersion = nil }

        let updater = updaterController.updater

        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)

        updater.publisher(for: \.automaticallyChecksForUpdates)
            .assign(to: &$automaticChecksEnabled)

        updater.publisher(for: \.automaticallyChecksForUpdates)
            .combineLatest(
                updater.publisher(for: \.automaticallyDownloadsUpdates)
            )
            .map { checks, downloads in checks && downloads }
            .assign(to: &$automaticUpdatesEnabled)
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ enabled: Bool) {
        let updater = updaterController.updater
        updater.automaticallyChecksForUpdates = enabled
        if !enabled { updater.automaticallyDownloadsUpdates = false }
    }

    /// Installing by itself needs the checks, so turning it on turns those
    /// on too; turning it off leaves "tell me" in place.
    func setAutomaticUpdates(_ enabled: Bool) {
        let updater = updaterController.updater
        if enabled { updater.automaticallyChecksForUpdates = true }
        updater.automaticallyDownloadsUpdates = enabled
    }
}

/// Ends a scheduled check once it has found a version, instead of leaving it
/// open until the user looks: Sparkle makes no further checks meanwhile, so a
/// newer version would go unnoticed. Asking for the update checks again and
/// shows Sparkle's window as usual.
private final class QuietChecks: NSObject, SPUUpdaterDelegate {
    var onFound: ((String) -> Void)?
    var onNoneFound: (() -> Void)?
    private let launchedAt = Date()

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        // "Install without asking" downloads by itself, and a critical
        // version may interrupt.
        guard updateCheck == .updatesInBackground,
              !updater.automaticallyDownloadsUpdates,
              !updateItem.isCriticalUpdate else { return }
        // Just opened by the user: Sparkle's window is welcome.
        if Date().timeIntervalSince(launchedAt) < 30, NSApp.isActive { return }
        let version = updateItem.displayVersionString
        DispatchQueue.main.async { [weak self] in self?.onFound?(version) }
        throw NSError(domain: "com.ozdmrysn.islo.updates", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "islo. \(version) is shown in the notch instead."
        ])
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        DispatchQueue.main.async { [weak self] in self?.onNoneFound?() }
    }
}

/// islo. has no Dock icon, so Sparkle's window for a scheduled check could
/// open behind everything and never be seen. The notch says it instead;
/// Sparkle's window comes up when the user asks for it.
private final class GentleReminder: NSObject, SPUStandardUserDriverDelegate {
    var onFound: ((String) -> Void)?
    var onSeen: (() -> Void)?

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Right after launch the window is welcome; later it would interrupt.
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        let version = update.displayVersionString
        DispatchQueue.main.async { [weak self] in self?.onFound?(version) }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        DispatchQueue.main.async { [weak self] in self?.onSeen?() }
    }

    func standardUserDriverWillFinishUpdateSession() {
        DispatchQueue.main.async { [weak self] in self?.onSeen?() }
    }
}
