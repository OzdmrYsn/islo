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
    /// A version found by a scheduled check that hasn't been looked at yet.
    @Published private(set) var availableVersion: String?

    private let updaterController: SPUStandardUpdaterController
    private let reminder = GentleReminder()

    private init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: reminder
        )
        reminder.onFound = { [weak self] version in self?.availableVersion = version }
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

/// Counts how many people use islo., and nothing about them. Once a day,
/// week and month (and once per installation) it downloads a tiny file from
/// islo.'s own GitHub releases; GitHub's public download counter is the
/// only thing that changes. No identifier, settings or usage is sent, and
/// it can be switched off in Settings › About.
@MainActor
final class UsageCounter {
    static let shared = UsageCounter()
    nonisolated static let enabledKey = "usage.countMe"

    private static let base = URL(string: "https://github.com/OzdmrYsn/islo/releases/download/usage/")!
    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var isSending = false
    /// Keeps no cookies or cache between requests.
    private let session = URLSession(configuration: .ephemeral)

    func start() {
        #if !DEBUG
        guard timer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            Task { @MainActor in await UsageCounter.shared.countIfDue() }
        }
        timer.tolerance = 5 * 60
        self.timer = timer
        // Not in the rush of launching.
        Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            await countIfDue()
        }
        #endif
    }

    private func countIfDue() async {
        // After the welcome guide only, and one round at a time.
        guard defaults.object(forKey: Self.enabledKey) as? Bool ?? true,
              AppSettings.shared.onboardingCompleted, !isSending else { return }
        isSending = true
        defer { isSending = false }
        for (file, period) in Self.periods(at: Date()) where defaults.string(forKey: "usage.last.\(file)") != period {
            guard let (_, response) = try? await session.data(from: Self.base.appendingPathComponent("\(file).txt")),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            defaults.set(period, forKey: "usage.last.\(file)")
        }
    }

    /// The same day for everyone (Istanbul's), so the daily numbers line up.
    nonisolated static func periods(at date: Date) -> [(file: String, period: String)] {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "Europe/Istanbul") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day, .weekOfYear, .yearForWeekOfYear], from: date)
        let year = parts.year ?? 0, month = parts.month ?? 0, day = parts.day ?? 0
        return [
            ("new", "1"),
            ("day", "\(year)-\(month)-\(day)"),
            ("week", "\(parts.yearForWeekOfYear ?? 0)-W\(parts.weekOfYear ?? 0)"),
            ("month", "\(year)-\(month)")
        ]
    }
}
