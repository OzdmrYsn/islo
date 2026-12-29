import AppKit
import Combine
import Darwin
import QuartzCore
import SwiftUI

/// A non-activating panel keeps media controls interactive without taking focus
/// away from the application the user is currently working in.
private final class FloatingNotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FloatingNotchWindowController: NSWindowController {
    private let mediaManager: MediaManager
    private let settings: AppSettings
    private let commandEchoManager: CommandEchoManager
    private let focusTimerManager: FocusTimerManager
    private let keepAwakeManager: KeepAwakeManager
    private let fileShelfManager: FileShelfManager
    private let clipboardHistoryManager: ClipboardHistoryManager
    private let notificationMonitor: NotificationMonitor
    /// Told whenever the notch goes off or back on screen.
    var onVisibilityChange: ((Bool) -> Void)?
    private var layout: NotchLayout
    private var currentSize: CGSize
    private var visibilityTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(
        mediaManager: MediaManager,
        settings: AppSettings,
        commandEchoManager: CommandEchoManager,
        focusTimerManager: FocusTimerManager,
        keepAwakeManager: KeepAwakeManager,
        fileShelfManager: FileShelfManager,
        clipboardHistoryManager: ClipboardHistoryManager,
        notificationMonitor: NotificationMonitor
    ) {
        self.mediaManager = mediaManager
        self.settings = settings
        self.commandEchoManager = commandEchoManager
        self.focusTimerManager = focusTimerManager
        self.keepAwakeManager = keepAwakeManager
        self.fileShelfManager = fileShelfManager
        self.clipboardHistoryManager = clipboardHistoryManager
        self.notificationMonitor = notificationMonitor

        let layout = NotchLayout(screen: Self.screen(for: settings.notchDisplay))
        self.layout = layout
        currentSize = layout.size(
            for: .idle,
            idleMode: settings.notchIdleMode
        )

        let panel = FloatingNotchPanel(
            contentRect: NSRect(origin: .zero, size: currentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        super.init(window: panel)

        configure(panel)
        installRootView(in: panel)
        reposition(animated: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(workspaceContextDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(workspaceContextDidChange),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        settings.$hideInFullScreen
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleVisibilityRefresh()
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self, selector: #selector(summonRequested), name: .isloToggle, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(summonRequested), name: .isloExpand, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(notchDidCollapse), name: .isloDidCollapse, object: nil
        )

        settings.$notchDisplay
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // The new value is set once this sink returns.
                DispatchQueue.main.async {
                    self?.refreshLayoutIfNeeded()
                    self?.reposition(animated: false)
                    self?.scheduleVisibilityRefresh()
                }
            }
            .store(in: &cancellables)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        visibilityTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        refreshLayoutIfNeeded()
        reposition(animated: false)
        refreshVisibility()
    }

    private func configure(_ panel: FloatingNotchPanel) {
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = false
        panel.animationBehavior = .none
        panel.identifier = NSUserInterfaceItemIdentifier("isloFloatingNotch")

        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.worksWhenModal = true

        // .statusBar is high enough for normal Spaces while remaining less
        // intrusive than .screenSaver. The latter can be chosen for a kiosk-like
        // build that must cover every possible full-screen window.
        panel.level = .statusBar

        var behavior: NSWindow.CollectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        behavior.remove(.managed)
        panel.collectionBehavior = behavior
    }

    private func installRootView(in panel: FloatingNotchPanel) {
        let rootView = DynamicNotchView(
            mediaManager: mediaManager,
            settings: settings,
            commandEchoManager: commandEchoManager,
            focusTimerManager: focusTimerManager,
            keepAwakeManager: keepAwakeManager,
            fileShelfManager: fileShelfManager,
            clipboardHistoryManager: clipboardHistoryManager,
            notificationMonitor: notificationMonitor,
            layout: layout
        ) { [weak self] preferredSize, animated in
            self?.resizeWindow(to: preferredSize, animated: animated)
        }

        // Keep the hosting view out of the window's content-view slot. When it
        // is the content view, SwiftUI also resizes the panel during layout
        // while this controller animates the frame; near the notch every
        // resize changes the safe area, and the loop makes AppKit abort.
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]

        let container = NSView(frame: NSRect(origin: .zero, size: currentSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = container.bounds
        container.addSubview(hostingView)
        panel.contentView = container
    }

    private func resizeWindow(to size: CGSize, animated: Bool) {
        currentSize = size
        reposition(animated: animated)
    }

    /// Recomputing both axes keeps the top edge and horizontal center fixed while
    /// the SwiftUI content changes between compact and expanded states.
    private func reposition(animated: Bool) {
        guard let window, let screen = preferredScreen else { return }

        // Always hangs from the top edge, notch or not.
        let targetFrame = NSRect(
            x: screen.frame.midX - currentSize.width / 2,
            y: screen.frame.maxY - currentSize.height,
            width: currentSize.width,
            height: currentSize.height
        )

        guard animated else {
            window.setFrame(targetFrame, display: true)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(
                controlPoints: 0.22,
                0.8,
                0.2,
                1
            )
            context.allowsImplicitAnimation = true
            window.animator().setFrame(targetFrame, display: true)
        }
    }

    private var preferredScreen: NSScreen? {
        Self.screen(for: settings.notchDisplay)
    }

    /// `NSScreen.screens.first` is the display that owns the menu bar, which is a
    /// better stable target for a top-center utility than `NSScreen.main` (the
    /// latter follows keyboard focus). The MacBook's own display when the user
    /// picked it and it is on (lid open).
    private static func screen(for choice: NotchDisplay) -> NSScreen? {
        let menuBarScreen = NSScreen.screens.first ?? NSScreen.main
        guard choice == .builtIn else { return menuBarScreen }
        return NSScreen.screens.first(where: \.isBuiltIn) ?? menuBarScreen
    }

    /// Screen safe-area values can change when the menu-bar display changes,
    /// an external monitor is attached, or the display configuration is restored
    /// after sleep. Rebuilding the root view also prevents stale notch geometry
    /// from being carried from one display to another.
    private func refreshLayoutIfNeeded() {
        let updatedLayout = NotchLayout(screen: preferredScreen)
        guard updatedLayout != layout else { return }

        layout = updatedLayout
        currentSize = updatedLayout.size(
            for: .idle,
            idleMode: settings.notchIdleMode
        )

        if let panel = window as? FloatingNotchPanel {
            installRootView(in: panel)
            // The rebuilt notch starts closed and never says so.
            isSummoned = false
        }
    }

    @objc
    private func screenParametersDidChange(_ notification: Notification) {
        refreshLayoutIfNeeded()
        reposition(animated: false)
        scheduleVisibilityRefresh()
    }

    @objc
    private func workspaceContextDidChange(_ notification: Notification) {
        scheduleVisibilityRefresh()
    }

    private func scheduleVisibilityRefresh() {
        visibilityTask?.cancel()
        visibilityTask = Task { @MainActor [weak self] in
            do {
                try await Task<Never, Never>.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            self?.refreshVisibility()
        }
    }

    /// The shortcut or "Show islo." brings the notch out over a full-screen
    /// app; it stays until it closes again.
    private var isSummoned = false
    private var isHiddenForFullScreen = false

    @objc
    private func summonRequested(_ notification: Notification) {
        guard isHiddenForFullScreen, let window else { return }
        isSummoned = true
        isHiddenForFullScreen = false
        window.orderFrontRegardless()
        notificationMonitor.setNotchVisible(true)
        onVisibilityChange?(true)
    }

    @objc
    private func notchDidCollapse(_ notification: Notification) {
        guard isSummoned else { return }
        isSummoned = false
        scheduleVisibilityRefresh()
    }

    private func refreshVisibility() {
        guard let window else { return }

        if settings.hideInFullScreen, !isSummoned, fullScreenCoversNotch {
            isHiddenForFullScreen = true
            NotificationCenter.default.post(
                name: .isloCollapse,
                object: nil
            )
            window.orderOut(nil)
            notificationMonitor.setNotchVisible(false)
            onVisibilityChange?(false)
        } else {
            isHiddenForFullScreen = false
            window.orderFrontRegardless()
            notificationMonitor.setNotchVisible(true)
            onVisibilityChange?(true)
        }
    }

    /// The notch's display shows a full-screen app: a full-screen Space on
    /// that display (whichever app is in front, so clicking onto another
    /// display doesn't bring the notch back over a film), or the frontmost
    /// app's window covering it.
    private var fullScreenCoversNotch: Bool {
        guard let screen = preferredScreen,
              let screenNumber = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
              ] as? NSNumber else {
            return false
        }
        let displayID = CGDirectDisplayID(screenNumber.uint32Value)

        // The Spaces answer settles it when macOS gives one; window geometry
        // is the fallback (and covers games that fill the screen without a
        // Space of their own only then).
        if let spaceResult = FullScreenSpaceDetector.isFullScreenSpace(processIdentifier: nil, displayID: displayID) {
            return spaceResult
        }

        guard let frontmostApplication = NSWorkspace.shared.frontmostApplication,
              frontmostApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return false
        }

        let displayBounds = CGDisplayBounds(displayID)
        let targetPID = frontmostApplication.processIdentifier

        let options: CGWindowListOption = [
            .optionOnScreenOnly,
            .excludeDesktopElements
        ]

        guard let windows = CGWindowListCopyWindowInfo(
            options,
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }

        let tolerance: CGFloat = 4
        return windows.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == targetPID,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.05,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(
                    dictionaryRepresentation: boundsDictionary
                  ) else {
                return false
            }

            return abs(bounds.minX - displayBounds.minX) <= tolerance &&
                abs(bounds.minY - displayBounds.minY) <= tolerance &&
                bounds.width >= displayBounds.width - tolerance &&
                bounds.height >= displayBounds.height - tolerance
        }
    }
}

/// AppKit reports screen geometry but doesn't expose whether another app owns
/// the active full-screen Space. The dynamically resolved WindowServer symbols
/// provide that missing bit without adding a private-framework link dependency.
/// If macOS ever removes them, the controller falls back to window geometry.
private enum FullScreenSpaceDetector {
    private typealias ConnectionFunction = @convention(c) () -> UInt32
    private typealias ManagedSpacesFunction = @convention(c) (
        UInt32
    ) -> Unmanaged<CFArray>

    /// With no process, any app's full-screen Space counts.
    static func isFullScreenSpace(
        processIdentifier: pid_t?,
        displayID: CGDirectDisplayID
    ) -> Bool? {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let connectionSymbol = dlsym(
                handle,
                "CGSMainConnectionID"
              ),
              let spacesSymbol = dlsym(
                handle,
                "CGSCopyManagedDisplaySpaces"
              ) else {
            return nil
        }

        let connectionFunction = unsafeBitCast(
            connectionSymbol,
            to: ConnectionFunction.self
        )
        let spacesFunction = unsafeBitCast(
            spacesSymbol,
            to: ManagedSpacesFunction.self
        )
        let managedSpaces = spacesFunction(
            connectionFunction()
        ).takeRetainedValue()

        guard let displays = managedSpaces as? [[String: Any]] else {
            return nil
        }

        let displayUUID = CGDisplayCreateUUIDFromDisplayID(
            displayID
        ).takeRetainedValue()
        let displayIdentifier = CFUUIDCreateString(
            nil,
            displayUUID
        ) as String

        guard let display = displays.first(where: {
            ($0["Display Identifier"] as? String) == displayIdentifier
        }), let currentSpace = display["Current Space"] as? [String: Any]
        else {
            return nil
        }

        let type = (currentSpace["type"] as? NSNumber)?.intValue
        let ownerPID = (currentSpace["pid"] as? NSNumber)?.int32Value
        return type == 4 && (processIdentifier == nil || ownerPID == processIdentifier)
    }
}

extension NSScreen {
    /// The Mac's own panel (a MacBook's display), not an external monitor.
    var isBuiltIn: Bool {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(CGDirectDisplayID(number.uint32Value)) != 0
    }
}
