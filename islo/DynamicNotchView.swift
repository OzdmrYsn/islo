import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum NotchPresentationState: Equatable {
    case idle
    case expanded
}

private enum ShelfFilter { case all, images, documents }


private enum ClipboardFilter { case all, text, links }

private enum FileDropTarget {
    case shelf
    case airDrop
}

private enum DashboardSection: String, CaseIterable {
    case home
    case agents
    case notifications
    case calendar
    case timer
    case shelf
    case clipboard
    case shortcuts
}

/// Derives the camera-housing geometry from AppKit's safe display regions.
/// This intentionally detects the active screen rather than a Mac model name,
/// so new MacBooks and external displays inherit the correct presentation.
struct NotchLayout: Equatable {
    let idleWidth: CGFloat
    let notchBandHeight: CGFloat
    let cameraHousingWidth: CGFloat
    let screenWidth: CGFloat

    private static let compactWingWidth: CGFloat = 50

    /// Without a camera housing, a resting islo. shrinks to an invisible
    /// strip at the top edge; reaching it with the pointer opens islo.
    private static let hiddenStripHeight: CGFloat = 5

    init(screen: NSScreen?) {
        guard let screen else {
            idleWidth = 176
            notchBandHeight = 0
            cameraHousingWidth = 0
            screenWidth = 724
            return
        }

        screenWidth = screen.frame.width

        #if DEBUG
        // `defaults write com.ozdmrysn.islo debug.simulateNoNotch -bool true`
        // shows the layout of a Mac without a notch.
        if UserDefaults.standard.bool(forKey: "debug.simulateNoNotch") {
            idleWidth = 176
            notchBandHeight = 0
            cameraHousingWidth = 0
            return
        }
        #endif

        guard screen.safeAreaInsets.top > 0,
              let leftArea = screen.auxiliaryTopLeftArea,
              let rightArea = screen.auxiliaryTopRightArea else {
            idleWidth = 176
            notchBandHeight = 0
            cameraHousingWidth = 0
            return
        }

        let measuredHousingWidth = rightArea.minX - leftArea.maxX
        let areasTouchTopEdge =
            abs(leftArea.maxY - screen.frame.maxY) < 1 &&
            abs(rightArea.maxY - screen.frame.maxY) < 1

        guard measuredHousingWidth > 0, areasTouchTopEdge else {
            idleWidth = 176
            notchBandHeight = 0
            cameraHousingWidth = 0
            return
        }

        cameraHousingWidth = measuredHousingWidth
        notchBandHeight = screen.safeAreaInsets.top
        idleWidth = measuredHousingWidth + Self.compactWingWidth * 2
    }

    var hasCameraHousing: Bool {
        cameraHousingWidth > 0 && notchBandHeight > 0
    }

    var compactWingWidth: CGFloat {
        Self.compactWingWidth
    }

    var idleHeight: CGFloat {
        hasCameraHousing ? notchBandHeight : 38
    }

    func size(
        for state: NotchPresentationState,
        idleMode: NotchIdleMode = .visibleIsland
    ) -> CGSize {
        switch state {
        case .idle:
            if idleMode == .hiddenMini {
                return hasCameraHousing
                    ? CGSize(width: cameraHousingWidth, height: notchBandHeight)
                    : CGSize(width: idleWidth, height: Self.hiddenStripHeight)
            }

            return CGSize(
                width: idleWidth,
                height: idleHeight
            )
        case .expanded:
            return CGSize(
                width: min(780, max(screenWidth - 24, 620)),
                height: hasCameraHousing ? 244 : 232
            )
        }
    }
}

struct DynamicNotchView: View {
    @ObservedObject private var mediaManager: MediaManager
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var commandEchoManager: CommandEchoManager
    @ObservedObject private var focusTimerManager: FocusTimerManager
    @ObservedObject private var keepAwakeManager: KeepAwakeManager
    @ObservedObject private var fileShelfManager: FileShelfManager
    @ObservedObject private var clipboardHistoryManager: ClipboardHistoryManager
    @ObservedObject private var notificationMonitor: NotificationMonitor
    @ObservedObject private var calendarManager = CalendarManager.shared
    @ObservedObject private var powerMonitor = PowerMonitor.shared
    @ObservedObject private var audioDevices = AudioDeviceManager.shared
    @ObservedObject private var privacyMonitor = PrivacyMonitor.shared
    @ObservedObject private var lyricsManager = LyricsManager.shared
    @ObservedObject private var weatherManager = WeatherManager.shared
    @ObservedObject private var screenshotMonitor = ScreenshotMonitor.shared
    @ObservedObject private var downloadMonitor = DownloadMonitor.shared
    @ObservedObject private var shortcutsManager = ShortcutsManager.shared
    @ObservedObject private var agentHub = AgentHub.shared
    /// Choices picked so far for a question with several parts.
    @State private var agentAnswers: [String: [String]] = [:]
    /// Requests sent to the terminal; the notch stops offering them.
    @State private var snoozedPermissions: Set<String> = []
    @State private var echoShownAt = Date.distantPast
    @State private var isMenuOpen = false
    @State private var ownWindowClickMonitor: Any?
    @AppStorage("dashboard.lyrics.visible") private var showsLyrics = false
    @State private var showsOutputPicker = false
    /// No song: Home shrinks the music card and gives the room to the day.
    /// Follows the player with a short delay, so a gap between two songs
    /// doesn't rearrange the page.
    @State private var isMediaQuiet = true
    /// The top-row button under the pointer; its name shows below it.
    @State private var hoveredNavigationItem: String?

    private let layout: NotchLayout
    private let onPreferredSizeChange: (CGSize, Bool) -> Void

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    @Environment(\.accessibilityReduceTransparency)
    private var reduceTransparency

    @Namespace private var artworkNamespace
    @Namespace private var navigationNamespace

    @State private var presentation: NotchPresentationState = .idle
    @State private var isPinned = false
    @State private var isPointerInside = false
    @State private var isInteracting = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var trackChangeTask: Task<Void, Never>?
    @State private var isTemporaryTrackPreview = false
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false
    @State private var expansionProgress: CGFloat = 0
    @State private var dashboardSection: DashboardSection = .home
    @State private var isFileDropTargeted = false
    @State private var isShelfTileTargeted = false
    @State private var isAirDropTileTargeted = false
    @State private var shelfFilter: ShelfFilter = .all
    @State private var clipboardFilter: ClipboardFilter = .all
    @State private var selectedClipboardID: UUID?
    @State private var notificationFilter: String?
    @State private var isCommandEchoVisible = false
    /// The event the HUD shows, fixed when it's accepted, so later events
    /// that aren't shown can't change what's on screen.
    @State private var displayedEcho: CommandEchoKind = .copied
    @State private var displayedEchoRevision = 0
    /// While the pointer is on a HUD with buttons it stays up.
    @State private var isEchoHovered = false
    @State private var showsForecast = false
    /// The day whose hours are open in the forecast; nil shows the days.
    @State private var openForecastDay: Date?
    /// The tab whose filter row shows the auto-clear choices.
    @State private var autoClearPicker: DashboardSection?
    @State private var echoActionDone: String?
    /// A meeting alert that arrived while the dashboard was open.
    @State private var pendingEventAlert: CalendarEventInfo?
    /// Any other alert that arrived while the dashboard was open.
    @State private var heldEcho: (kind: CommandEchoKind, at: Date)?
    /// When the HUD on screen is due to go.
    @State private var echoDeadline = Date.distantPast
    @State private var commandEchoTask: Task<Void, Never>?
    @State private var pendingSkipDirection: MediaSkipDirection?
    /// The call or AirDrop the notch has already made room for.
    @State private var announcedRequest: String?
    /// The visible silhouette. It animates inside a window that only ever
    /// jumps in size, so the notch always grows from the top edge.
    @State private var surfaceSize: CGSize = .zero
    @State private var windowMargin: CGFloat = 0
    @State private var windowSettleTask: Task<Void, Never>?
    /// The resting island shows its wings only while music plays.
    @State private var showsIdleWings = false
    @State private var idleWingsTask: Task<Void, Never>?
    /// Draws nothing over the camera housing once it has fully shrunk back.
    @State private var isIdleSurfaceConcealed = true
    /// Closes the open notch once the pointer has left it, however it opened.
    @State private var autoCloseTask: Task<Void, Never>?
    @State private var outsideClickMonitor: Any?
    /// ⌘C while the screenshot preview is up.
    @State private var screenshotCopyMonitors: [Any] = []

    init(
        mediaManager: MediaManager,
        settings: AppSettings,
        commandEchoManager: CommandEchoManager,
        focusTimerManager: FocusTimerManager,
        keepAwakeManager: KeepAwakeManager,
        fileShelfManager: FileShelfManager,
        clipboardHistoryManager: ClipboardHistoryManager,
        notificationMonitor: NotificationMonitor,
        layout: NotchLayout,
        onPreferredSizeChange: @escaping (CGSize, Bool) -> Void = { _, _ in }
    ) {
        _mediaManager = ObservedObject(wrappedValue: mediaManager)
        _settings = ObservedObject(wrappedValue: settings)
        _commandEchoManager = ObservedObject(wrappedValue: commandEchoManager)
        _focusTimerManager = ObservedObject(wrappedValue: focusTimerManager)
        _keepAwakeManager = ObservedObject(wrappedValue: keepAwakeManager)
        _fileShelfManager = ObservedObject(wrappedValue: fileShelfManager)
        _clipboardHistoryManager = ObservedObject(wrappedValue: clipboardHistoryManager)
        _notificationMonitor = ObservedObject(wrappedValue: notificationMonitor)
        self.layout = layout
        self.onPreferredSizeChange = onPreferredSizeChange
    }

    private var renderedSurface: some View {
        ZStack(alignment: .top) {
            if isFileDropHUDVisible {
                fileDropHUD
                    .transition(.opacity)
            } else if isCommandEchoVisible {
                commandEchoHUD
                    .transition(.opacity)
            } else if presentation == .idle {
                compactContent
                    .transition(.opacity)
            } else {
                dashboardExpandedContent
                    .transition(.opacity)
            }
        }
        // Content is laid out at its final size; the animated surface around
        // it reveals it from the top instead of reflowing mid-animation.
        .frame(
            width: preferredSize.width,
            height: preferredSize.height,
            alignment: .top
        )
        .frame(
            width: surfaceSize.width,
            height: surfaceSize.height,
            alignment: .top
        )
        .animation(presentationAnimation, value: isFileDropHUDVisible)
        .background {
            if isSurfaceConcealed {
                Color.clear
            } else if isCommandEchoVisible || isFileDropHUDVisible {
                notchShape.fill(Color.black)
            } else {
                notchBackground
            }
        }
        .clipShape(notchShape)
        .overlay {
            // No black bezel to blend into: a hairline keeps the edge
            // visible over a dark menu bar.
            if !layout.hasCameraHousing, !isSurfaceConcealed {
                notchShape
                    .stroke(primaryColor.opacity(0.13), lineWidth: 0.5)
            }
        }
        .contentShape(notchShape)
        // Anywhere outside the two tiles counts as the shelf.
        .onDrop(
            of: [UTType.fileURL.identifier],
            isTargeted: $isFileDropTargeted
        ) { providers in
            handleFileDrop(providers, to: .shelf)
        }
    }

    /// Shown the moment files are picked up anywhere, so the notch can be
    /// aimed at, and while files hover over it.
    private var isFileDropHUDVisible: Bool {
        settings.dashboardFileShelfEnabled && !fileShelfManager.isOwnDragActive && (
            isFileDropTargeted || isShelfTileTargeted || isAirDropTileTargeted ||
                (fileShelfManager.isFileDragActive && presentation == .idle)
        )
    }

    private func handleFileDrop(
        _ providers: [NSItemProvider],
        to target: FileDropTarget
    ) -> Bool {
        guard settings.dashboardFileShelfEnabled else { return false }
        switch target {
        case .shelf:
            // Something dragged out of the notch and let go over it again.
            guard !fileShelfManager.isOwnDragActive else { return false }
            let accepted = fileShelfManager.receive(providers)
            if accepted {
                isPinned = true
                setPresentation(.expanded)
                selectDashboardSection(.shelf)
            }
            return accepted
        case .airDrop:
            return fileShelfManager.sendViaAirDrop(providers)
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            renderedSurface
                .onContinuousHover(perform: handleContinuousHover)
                .contextMenu { surfaceContextMenu }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            scrubValue = mediaManager.playbackPosition
            expansionProgress = presentation == .expanded ? 1 : 0
            showsIdleWings = mediaManager.isPlaying
            surfaceSize = preferredSize
            isIdleSurfaceConcealed = true
            onPreferredSizeChange(preferredSize, false)
        }
        .task(id: mediaManager.hasActiveTrack) {
            let isQuiet = !mediaManager.hasActiveTrack
            guard isQuiet != isMediaQuiet else { return }
            if isQuiet, presentation == .expanded {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
            }
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88)) {
                isMediaQuiet = isQuiet
            }
        }
        .onDisappear {
            hoverTask?.cancel()
            trackChangeTask?.cancel()
            commandEchoTask?.cancel()
            windowSettleTask?.cancel()
            idleWingsTask?.cancel()
            stopAutoCloseWatch()
            setScreenshotCopyKey(enabled: false)
        }
        .onChange(of: shownScreenshot?.url) { url in
            setScreenshotCopyKey(enabled: url != nil)
        }
        .onReceive(weatherManager.$rainAlertRevision.dropFirst()) { _ in
            guard let outlook = weatherManager.rainAlert else { return }
            commandEchoManager.showRain(outlook)
        }
        .onReceive(mediaManager.$isPlaying.dropFirst().removeDuplicates()) { playing in
            updateIdleWings(isPlaying: playing)
        }
        .onReceive(mediaManager.$playbackPosition) { newValue in
            guard !isScrubbing else { return }
            scrubValue = newValue
        }
        .onReceive(mediaManager.$duration) { newDuration in
            guard !isScrubbing else { return }
            scrubValue = min(scrubValue, max(newDuration, 0))
        }
        .onChange(of: settings.activationMode) { mode in
            if mode == .click,
               !isPinned,
               !isTemporaryTrackPreview,
               presentation == .expanded {
                setPresentation(.idle)
            }
        }
        .onChange(of: settings.notchIdleMode) { _ in
            guard presentation == .idle else { return }
            resizeSurface(to: preferredSize, animation: presentationAnimation)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .isloExpand)
        ) { _ in
            hoverTask?.cancel()
            trackChangeTask?.cancel()
            isTemporaryTrackPreview = false
            isPinned = true
            setPresentation(.expanded)
        }
        .onReceive(mediaManager.$trackChangeRevision.dropFirst()) { _ in
            showTrackChangePreviewIfNeeded()
        }
        #if DEBUG
        .onReceive(
            NotificationCenter.default.publisher(for: Notification.Name("com.ozdmrysn.islo.debug.section"))
        ) { note in
            if let name = note.object as? String, let section = DashboardSection(rawValue: name) {
                dashboardSection = section
            }
        }
        #endif
        // Next run-loop pass, once the artist and album have caught up too.
        .onReceive(mediaManager.$trackName.removeDuplicates().receive(on: RunLoop.main)) { _ in
            if showsLyrics { loadLyrics() }
        }
        // Two songs in a row can share a title; the track itself changing
        // is what counts.
        .onReceive(mediaManager.$trackChangeRevision.dropFirst().receive(on: RunLoop.main)) { _ in
            if showsLyrics { loadLyrics() }
        }
        .onChange(of: settings.lyricsEnabled) { enabled in
            if !enabled { lyricsManager.reset() }
        }
        // Skipped while paused: no "now playing", but the lyrics follow.
        .onChange(of: mediaManager.trackName) { _ in
            if showsLyrics { loadLyrics() }
        }
        .onReceive(mediaManager.$volume.dropFirst().removeDuplicates()) { value in
            guard settings.dashboardCommandEchoEnabled else { return }
            commandEchoManager.showVolume(value)
        }
        .onReceive(commandEchoManager.$revision.dropFirst()) { _ in
            showCommandEchoIfNeeded()
        }
        .onChange(of: isTimerLive) { _ in
            refreshIdleSurface()
        }
        .onChange(of: isPrivacyLive) { _ in
            refreshIdleSurface()
        }
        .onChange(of: isDownloadLive) { _ in
            refreshIdleSurface()
        }
        .onReceive(screenshotMonitor.$revision.dropFirst()) { _ in
            guard let capture = screenshotMonitor.latest else { return }
            commandEchoManager.showScreenshot(capture)
        }
        .onReceive(downloadMonitor.$finishRevision.dropFirst()) { _ in
            guard let download = downloadMonitor.lastFinished else { return }
            commandEchoManager.showDownloadFinished(download)
        }
        .onReceive(privacyMonitor.$startRevision.dropFirst()) { _ in
            commandEchoManager.showPrivacy(privacyMonitor.usage)
        }
        .onReceive(focusTimerManager.$finishRevision.dropFirst()) { _ in
            commandEchoManager.showTimerFinished(focusTimerManager.lastFinish)
        }
        .onReceive(powerMonitor.$eventRevision.dropFirst()) { _ in
            commandEchoManager.showPower(powerMonitor.lastEvent)
        }
        .onReceive(audioDevices.$headphoneRevision.dropFirst()) { _ in
            guard let battery = audioDevices.lastHeadphones else { return }
            commandEchoManager.showHeadphones(battery)
        }
        .onReceive(calendarManager.$alertRevision.dropFirst()) { _ in
            guard let event = calendarManager.alertEvent else { return }
            // The HUD only shows over the closed notch; keep it for later.
            if presentation == .idle {
                commandEchoManager.showUpcomingEvent(event)
            } else {
                pendingEventAlert = event
            }
        }
        .onChange(of: settings.dashboardFocusTimerEnabled) { enabled in
            guard !enabled else { return }
            if dashboardSection == .timer { dashboardSection = .home }
            // Off means off: no hidden countdown ringing later.
            focusTimerManager.reset()
        }
        .onChange(of: settings.calendarEnabled) { enabled in
            if !enabled, dashboardSection == .calendar { dashboardSection = .home }
        }
        .onChange(of: settings.dashboardFileShelfEnabled) { enabled in
            if !enabled, dashboardSection == .shelf { dashboardSection = .home }
        }
        .onChange(of: settings.dashboardClipboardEnabled) { enabled in
            if !enabled, dashboardSection == .clipboard { dashboardSection = .home }
        }
        .onChange(of: settings.agentsEnabled) { enabled in
            if !enabled, dashboardSection == .agents { dashboardSection = .home }
        }
        .onChange(of: isAgentLive) { _ in
            refreshIdleSurface()
        }
        // A request answered in the terminal takes its HUD with it.
        .onChange(of: agentHub.pending) { pending in
            if isCommandEchoVisible, case .agentPermission(let shown) = displayedEcho, !pending.contains(where: { $0.id == shown.id }) { dismissEcho() }
            agentAnswers = agentAnswers.filter { key, _ in pending.contains { $0.id == key } }
        }
        // A request stays in the notch until it is answered: whatever
        // covered it, it comes back when the notch is free again.
        .onChange(of: isCommandEchoVisible) { visible in
            if !visible {
                reofferRequest()
                reofferPermission()
            }
        }
        .onChange(of: presentation) { state in
            if state == .idle {
                reofferRequest()
                reofferPermission()
            }
        }
        // A ringing call or an AirDrop: shown with its buttons for as long
        // as macOS keeps its banner, and kept up to date with it.
        .onReceive(notificationMonitor.$liveRequest) { request in
            guard let request else {
                announcedRequest = nil
                if isCommandEchoVisible, case .request = displayedEcho { dismissEcho() }
                return
            }
            guard settings.dashboardNotificationsEnabled else { return }
            // A call that starts ringing takes the notch even from the open
            // dashboard, once; opening the dashboard again during the call
            // is the user's choice and is left alone.
            let isNew = announcedRequest != request.bannerIdentifier
            announcedRequest = request.bannerIdentifier
            if presentation != .idle {
                guard isNew else { return }
                hoverTask?.cancel()
                isPinned = false
                setPresentation(.idle)
                // As soon as the dashboard has let go of the notch.
                DispatchQueue.main.async { commandEchoManager.showRequest(request) }
                return
            }
            commandEchoManager.showRequest(request)
        }
        .onChange(of: settings.dashboardNotificationsEnabled) { enabled in
            if !enabled, dashboardSection == .notifications { dashboardSection = .home }
        }
        .onChange(of: settings.shortcutsEnabled) { enabled in
            if !enabled, dashboardSection == .shortcuts { dashboardSection = .home }
        }
        .onChange(of: dashboardSection) { section in
            if section == .notifications { notificationMonitor.markAllRead() }
            // Files renamed, moved or binned since they were shelved.
            if section == .shelf { fileShelfManager.revalidate() }
        }
        // A right-click menu reaches past the notch; the pointer on it hasn't
        // left.
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in isMenuOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in isMenuOpen = false }
        .onChange(of: canShowLevels) { commandEchoManager.setCanShowLevels($0) }
        // Settings opens beside the notch, not under it.
        .onReceive(NotificationCenter.default.publisher(for: .isloShowSettings)) { _ in
            if presentation == .expanded { closeOpenNotch() }
        }
        // macOS's banner only steps aside while the closed notch can show it.
        .onChange(of: presentation) { state in
            notificationMonitor.setNotchReady(state == .idle)
        }
        // A rebuilt view (display change) starts closed without a change.
        .onAppear {
            notificationMonitor.setNotchReady(presentation == .idle)
            commandEchoManager.setCanShowLevels(canShowLevels)
            reofferRequest()
            reofferPermission()
        }
        .onReceive(notificationMonitor.$announcementRevision.dropFirst()) { _ in
            guard settings.dashboardNotificationsEnabled,
                  let latest = notificationMonitor.latest else { return }
            if presentation == .expanded {
                // Already reading them; don't count it as unread.
                if dashboardSection == .notifications { notificationMonitor.markAllRead() }
                return
            }
            commandEchoManager.showNotification(latest)
        }
        .onChange(of: isFileDropHUDVisible) { _ in
            resizeSurface(to: preferredSize, animation: presentationAnimation)
        }
        .onChange(of: settings.dashboardKeepAwakeEnabled) { enabled in
            if !enabled { keepAwakeManager.turnOff() }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .isloToggle)
        ) { _ in
            hoverTask?.cancel()
            trackChangeTask?.cancel()
            isTemporaryTrackPreview = false
            if presentation == .expanded {
                isPinned = false
                setPresentation(.idle)
            } else {
                isPinned = true
                setPresentation(.expanded)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .isloCollapse)
        ) { _ in
            hoverTask?.cancel()
            trackChangeTask?.cancel()
            isTemporaryTrackPreview = false
            isPinned = false
            setPresentation(.idle)
        }
        .accessibilityElement(children: .contain)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var surfaceContextMenu: some View {
        Menu(localized("Çentik Boşta Görünümü", "Notch Idle Appearance")) {
            ForEach(NotchIdleMode.allCases) { mode in
                Button {
                    settings.notchIdleMode = mode
                } label: {
                    Label(
                        mode.title(language: settings.language),
                        systemImage: settings.notchIdleMode == mode
                            ? "checkmark"
                            : mode.symbolName
                    )
                }
            }
        }

        Menu(localized("Açılma Davranışı", "Opening Behavior")) {
            ForEach(NotchActivationMode.allCases) { mode in
                Button {
                    settings.activationMode = mode
                } label: {
                    Label(
                        mode.title(language: settings.language),
                        systemImage: settings.activationMode == mode
                            ? "checkmark"
                            : "cursorarrow.motionlines"
                    )
                }
            }
        }

        Button(localized("Ayarlar…", "Settings…")) {
            NotificationCenter.default.post(
                name: .isloShowSettings,
                object: nil
            )
        }

        Divider()

        Button(localized("islo.'dan Çık", "Quit islo.")) {
            NSApp.terminate(nil)
        }
    }

    // MARK: - Compact UI

    private var compactContent: some View {
        Button {
            hoverTask?.cancel()
            trackChangeTask?.cancel()
            isTemporaryTrackPreview = false
            if idleActivity == .timer { dashboardSection = .timer }
            if idleActivity == .agent { dashboardSection = .agents }
            isPinned = true
            setPresentation(.expanded)
        } label: {
            Group {
                if layout.hasCameraHousing {
                    // Fades with the wings as they slide into the notch.
                    notchedCompactContent
                } else {
                    standardCompactContent
                }
            }
            .opacity(isHiddenMiniIdle ? 0 : 1)
            .accessibilityHidden(isHiddenMiniIdle)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(notchShape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(compactAccessibilityText))
        .accessibilityHint(Text(localized("islo.'yu açar", "Opens islo.")))
        .help(localized("islo.'yu aç", "Open islo."))
    }

    private var notchedCompactContent: some View {
        // Music and timers hug the camera housing; the camera/mic state sits
        // in the middle of its narrower wings, clear of the housing's edge.
        let isPrivacy = idleActivity == .privacy
        // Centred in the part of the wing the outer curve leaves visible.
        let outerInset = isPrivacy ? bodyInset : 0
        return HStack(spacing: 0) {
            compactLeadingWing
                .frame(width: idleWingWidth - outerInset, alignment: isPrivacy ? .center : .trailing)
                .padding(.leading, outerInset)
                // The left wing's outer corner is free (its content hugs the
                // camera housing), so the camera/mic dot sits there.
                .overlay(alignment: .leading) { privacyCornerDot.padding(.leading, 7) }

            Color.clear
                .frame(width: layout.cameraHousingWidth)
                .accessibilityHidden(true)

            compactTrailingWing
                .frame(width: idleWingWidth - outerInset, alignment: isPrivacy ? .center : .leading)
                .padding(.trailing, outerInset)
                .accessibilityHidden(true)
        }
    }

    /// The camera/mic state needs less room than music: its dots and the
    /// icon of the app using them.
    private var idleWingWidth: CGFloat {
        idleActivity == .privacy ? 40 : layout.compactWingWidth
    }

    /// The app using the camera or microphone, by its icon; a camera or
    /// microphone symbol when macOS doesn't say which app it is.
    @ViewBuilder
    private var privacyAppBadge: some View {
        let usage = privacyMonitor.usage
        if let name = usage.appName,
           let icon = ViewCache.runningAppIcon(named: name) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
                .help(name)
        } else {
            Image(systemName: usage.camera ? "video.fill" : "mic.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.85))
                .help(usage.appName ?? privacyKindText(usage))
        }
    }

    private var standardCompactContent: some View {
        HStack(spacing: 8) {
            compactLeadingWing

            Spacer(minLength: 30)

            compactTrailingWing
                .accessibilityHidden(true)
        }
        .padding(.horizontal, bodyInset + 8)
        .overlay { privacyCornerDot }
    }

    /// What the closed notch's wings show, most urgent first.
    private enum IdleActivity {
        case none
        case music
        case timer
        case download
        case agent
        case privacy
    }

    /// An agent is busy, or stopped for the user.
    private var isAgentLive: Bool {
        settings.agentsEnabled && (agentHub.workingCount > 0 || agentHub.waitingCount > 0)
    }

    private var isDownloadLive: Bool {
        settings.downloadsEnabled && !downloadMonitor.active.isEmpty
    }

    private var isPrivacyLive: Bool {
        settings.privacyIndicatorEnabled && privacyMonitor.usage.isActive
    }

    private var isTimerLive: Bool {
        settings.dashboardFocusTimerEnabled
            && settings.liveTimerInNotch
            && focusTimerManager.isRunning
    }

    private var idleActivity: IdleActivity {
        if isTimerLive { return .timer }
        if isDownloadLive { return .download }
        if isAgentLive { return .agent }
        if showsIdleWings { return .music }
        if isPrivacyLive { return .privacy }
        return .none
    }

    @ViewBuilder
    private var compactLeadingWing: some View {
        switch idleActivity {
        case .timer:
            timerMiniRing
        case .download:
            downloadMiniRing
        case .agent:
            agentMiniMark
        case .privacy:
            PrivacyDots(usage: privacyMonitor.usage, size: 8)
        case .music, .none:
            artwork(size: 27, cornerRadius: 7)
        }
    }

    private var compactTrailingWing: some View {
        compactTrailingContent
    }

    /// A small camera/microphone dot while music or a timer fills the wings.
    @ViewBuilder
    private var privacyCornerDot: some View {
        if isPrivacyLive, idleActivity != .privacy {
            PrivacyDots(usage: privacyMonitor.usage, size: 5)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var compactTrailingContent: some View {
        switch idleActivity {
        case .download:
            Text(percentText(Int((downloadMonitor.overallFraction * 100).rounded())))
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        case .privacy:
            privacyAppBadge
        case .agent:
            agentWingStatus
        case .timer:
            Text(focusTimerManager.formattedTime)
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .contentTransition(.numericText(countsDown: true))
                .animation(.easeOut(duration: 0.2), value: focusTimerManager.remainingSeconds)
        case .music, .none:
            // Nothing is drawn while the notch hides; don't animate either.
            PlaybackWaveform(isPlaying: mediaManager.isPlaying && !isSurfaceConcealed, color: playbackIndicatorColor)
        }
    }

    /// Download progress as a small ring around an arrow; a count when
    /// several files are coming in.
    private var downloadMiniRing: some View {
        let fraction = downloadMonitor.overallFraction
        let count = downloadMonitor.active.count
        return ZStack {
            Circle().stroke(Color.white.opacity(0.16), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(fraction, 0.02))
                .stroke(Color.green, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.3), value: fraction)
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 8, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color.green)
            } else {
                Image(systemName: downloadMonitor.active.first?.isAirDrop == true ? "dot.radiowaves.left.and.right" : "arrow.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.green)
            }
        }
        .frame(width: 20, height: 20)
    }

    /// The time left as a small ring, with the phase as its icon.
    private var timerMiniRing: some View {
        let remaining = 1 - focusTimerManager.progress
        let tint = focusTimerManager.isBreak ? Color.mint : accent
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.16), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(remaining, 0.01))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.25), value: remaining)
            Image(systemName: focusTimerManager.mode == .timer
                  ? "timer"
                  : (focusTimerManager.isBreak ? "cup.and.saucer.fill" : "brain.head.profile"))
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(tint)
        }
        .frame(width: 20, height: 20)
    }

    private var playbackIndicatorColor: Color {
        mediaManager.isPlaying
            ? accent
            : primaryColor.opacity(0.55)
    }

    // MARK: - Expanded UI

    private var dashboardExpandedContent: some View {
        VStack(spacing: 0) {
            dashboardNavigationRow
            dashboardStage
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(dashboardSceneBackground)
    }

    // MARK: - Dashboard sections

    private var dashboardCardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }

    private var dashboardGlassCard: LinearGradient {
        LinearGradient(
            colors: [.white.opacity(0.11), .white.opacity(0.05)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// The rounded glass card every section is built from, so the inside of
    /// the notch follows its soft outline instead of square panes.
    private func dashboardCard<Content: View>(
        padding: CGFloat = 14,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(dashboardCardShape.fill(dashboardGlassCard))
            .overlay(dashboardCardShape.strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5))
            .clipShape(dashboardCardShape)
    }

    /// Home keeps the summary column on the right; every other section uses
    /// the full width for its own layout.
    private var dashboardStage: some View {
        Group {
            switch dashboardSection {
            case .home: dashboardHomeSection
            case .agents: dashboardAgentsSection
            case .notifications: dashboardNotificationsSection
            case .calendar: dashboardCalendarSection
            case .timer: dashboardTimerSection
            case .shelf: dashboardShelfSection
            case .clipboard: dashboardClipboardSection
            case .shortcuts: dashboardShortcutsSection
            }
        }
        .padding(.horizontal, bodyPadding(16, gap: 12))
        .padding(.bottom, 16)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(primaryColor.opacity(0.5))
    }

    private func filterChip(
        _ title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(isSelected ? Color.black : primaryColor.opacity(0.75))
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(Capsule().fill(isSelected ? Color.white : Color.clear))
                .overlay(
                    Capsule().strokeBorder(
                        isSelected ? Color.clear : primaryColor.opacity(0.18),
                        lineWidth: 1
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// A small clock in a tab's filter row: just the icon when off, the
    /// time when on. It turns the row into the choices.
    private func autoClearButton(_ section: DashboardSection, _ interval: AutoClearInterval) -> some View {
        let isOn = interval != .never
        let help = isOn
            ? localized("Otomatik temizleme: \(interval.title(language: settings.language))", "Clears after \(interval.title(language: settings.language))")
            : localized("Otomatik temizleme kapalı", "Automatic clearing is off")
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { autoClearPicker = section }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 9.5, weight: .bold))
                if isOn {
                    Text(autoClearShortTitle(interval))
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isOn ? accent : primaryColor.opacity(0.75))
            .padding(.horizontal, isOn ? 9 : 0)
            .frame(minWidth: 24, minHeight: 24)
            .background(Capsule().fill(isOn ? accent.opacity(0.14) : primaryColor.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(help))
    }

    /// Takes the filter row's place while choosing; picking closes it.
    private func autoClearChooser(_ selection: Binding<AutoClearInterval>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(accent)
            Text(localized("Otomatik temizle", "Clear after"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.6))
                .lineLimit(1)
                .padding(.trailing, 2)
            ForEach(AutoClearInterval.allCases) { interval in
                filterChip(interval.title(language: settings.language), isSelected: selection.wrappedValue == interval) {
                    selection.wrappedValue = interval
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        withAnimation(.easeOut(duration: 0.18)) { autoClearPicker = nil }
                    }
                }
            }
            Spacer(minLength: 0)
            roundIconButton("checkmark", label: localized("Tamam", "Done"), size: 24) {
                withAnimation(.easeOut(duration: 0.18)) { autoClearPicker = nil }
            }
        }
        .transition(.opacity)
    }

    private func autoClearShortTitle(_ interval: AutoClearInterval) -> String {
        switch interval {
        case .never: ""
        case .hour: localized("1 sa", "1h")
        case .day: localized("1 gün", "1d")
        case .week: localized("1 hf", "1w")
        }
    }

    private func roundIconButton(
        _ symbol: String,
        label: String,
        filled: Bool = false,
        size: CGFloat = 28,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(filled ? Color.black : primaryColor.opacity(0.85))
                .frame(width: size, height: size)
                .background(Circle().fill(filled ? Color.white : primaryColor.opacity(0.1)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(Text(label))
    }

    private func emptyState(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .light))
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(primaryColor.opacity(0.42))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Home

    private var dashboardHomeSection: some View {
        HStack(spacing: 14) {
            dashboardCard {
                if isMediaQuiet {
                    quietMediaPane.transition(.opacity)
                } else {
                    dashboardMediaPane.transition(.opacity)
                }
            }
            .background(mediaArtworkGlow)
            .frame(width: isMediaQuiet ? 172 : nil)

            dashboardCard { dashboardSidePane }
                .frame(width: isMediaQuiet ? nil : 238)
        }
    }

    /// Nothing playing: the players to open, and the sound controls, which
    /// are useful without a song too.
    private var quietMediaPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsOutputPicker {
                quietOutputPicker
            } else {
                Text(localized("Çalan bir şey yok", "Nothing playing"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(primaryColor.opacity(0.72))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 6)

                VStack(spacing: 6) {
                    ForEach([MediaSource.spotify, .appleMusic], id: \.self) { player in
                        openPlayerButton(player)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 8) {
                    outputButton
                    volumeSection
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func openPlayerButton(_ player: MediaSource) -> some View {
        if let bundleIdentifier = player.bundleIdentifier,
           let icon = ViewCache.appIcon(bundleIdentifier: bundleIdentifier) {
            let name = player == .spotify ? "Spotify" : "Music"
            let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
            Button {
                openApplication(bundleIdentifier: bundleIdentifier)
            } label: {
                HStack(spacing: 8) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                    Text(name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(primaryColor.opacity(0.88))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(shape.fill(primaryColor.opacity(0.075)))
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .help(player == .spotify ? localized("Spotify'ı aç", "Open Spotify") : localized("Music'i aç", "Open Music"))
            .accessibilityLabel(Text(player == .spotify ? localized("Spotify'ı aç", "Open Spotify") : localized("Music'i aç", "Open Music")))
        }
    }

    /// The outputs as a list: the small card has no room for a row of chips.
    private var quietOutputPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 0) {
                sectionLabel(localized("Ses çıkışı", "Sound output"))
                Spacer(minLength: 0)
                roundIconButton("xmark", label: localized("Kapat", "Close"), size: 22) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { showsOutputPicker = false }
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(audioDevices.outputs) { device in
                        let isCurrent = device.id == audioDevices.currentOutputID
                        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                        Button {
                            audioDevices.select(device)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { showsOutputPicker = false }
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: device.symbolName)
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 14)
                                Text(device.name)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(isCurrent ? accent : primaryColor.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(minHeight: 30)
                            .background(shape.fill(isCurrent ? accent.opacity(0.16) : primaryColor.opacity(0.07)))
                            .contentShape(shape)
                        }
                        .buttonStyle(.plain)
                        .help(device.name)
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
            }
        }
        .transition(.opacity)
    }

    /// One thin line for the date, then what is going on right now, then
    /// the things worth one click. No placeholders: a quiet day shows the
    /// forecast instead of empty cards. Without a song it is wide: agenda
    /// and forecast side by side, bigger text and named buttons.
    private var dashboardSidePane: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: isMediaQuiet ? 7 : 5) {
                    if isMediaQuiet {
                        Text(formatted(context.date, template: "dMMMMEEEE"))
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(primaryColor)
                    } else {
                        Text(formatted(context.date, template: "EEE").uppercased(with: interfaceLocale))
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(Color.red.opacity(0.85))
                        Text(dashboardDate(context.date))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(primaryColor)
                    }
                    Text(dashboardTime(context.date))
                        .font(.system(size: isMediaQuiet ? 13 : 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(primaryColor.opacity(0.5))
                    Spacer(minLength: 4)
                    weatherChip
                        .fixedSize()
                        .layoutPriority(1)
                }
                .lineLimit(1)
                .help(dashboardLongDate(context.date))

                dashboardNowPane(now: context.date)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                dashboardQuickActions
            }
        }
    }

    /// What deserves a look right now, most pressing first.
    private enum NowItem: Hashable {
        case permission(AgentPermission)
        case agent(AgentSession)
        case timer
        case event(CalendarEventInfo)
        case download
        case notification(CapturedNotification)
        case weather

        static func == (lhs: NowItem, rhs: NowItem) -> Bool { lhs.key == rhs.key }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }

        var key: String {
            switch self {
            case let .permission(permission): "permission-\(permission.id)"
            case let .agent(session): "agent-\(session.id)-\(session.state == .waiting)"
            case .timer: "timer"
            case let .event(event): "event-\(event.id)"
            case .download: "download"
            case let .notification(item): "notification-\(item.id)"
            case .weather: "weather"
            }
        }
    }

    /// Live things first (a running timer, a meeting within the hour, a
    /// download, an unread notification), then what's merely next.
    private func nowItems(now: Date) -> [NowItem] {
        var items: [NowItem] = []
        let events = settings.calendarEnabled && calendarManager.authorization == .granted
            ? calendarManager.agenda(at: now).filter { !$0.isAllDay }
            : []
        let soon = events.first { $0.isOngoing(at: now) || $0.start.timeIntervalSince(now) <= 3600 }

        if settings.agentsEnabled {
            if let permission = agentHub.pending.first {
                items.append(.permission(permission))
            } else if let session = agentHub.sessions.first(where: { $0.state == .waiting })
                ?? agentHub.sessions.first(where: { $0.state == .working }) {
                items.append(.agent(session))
            }
        }
        if settings.dashboardFocusTimerEnabled,
           focusTimerManager.isRunning
            || (focusTimerManager.remainingSeconds > 0
                && focusTimerManager.remainingSeconds < focusTimerManager.totalSeconds) {
            items.append(.timer)
        }
        if let soon { items.append(.event(soon)) }
        if !downloadMonitor.active.isEmpty { items.append(.download) }
        if settings.dashboardNotificationsEnabled, notificationMonitor.unreadCount > 0,
           let latest = notificationMonitor.items.first {
            items.append(.notification(latest))
        }
        if let next = events.first(where: { $0.id != soon?.id }) { items.append(.event(next)) }
        if settings.weatherEnabled, weatherManager.snapshot != nil { items.append(.weather) }
        return items
    }

    /// Nothing live: the forecast gets the whole pane.
    private func isNowPaneQuiet(_ items: [NowItem]) -> Bool {
        items.allSatisfy { if case .weather = $0 { true } else { false } }
    }

    /// Everything but the forecast row.
    private func liveNowItems(_ items: [NowItem]) -> [NowItem] {
        items.filter { if case .weather = $0 { false } else { true } }
    }

    /// The wide pane shows one or two rows and the hours together; with more
    /// going on, the rows take the whole width.
    private func showsAgendaAndForecast(_ items: [NowItem]) -> Bool {
        guard isMediaQuiet, settings.weatherEnabled,
              weatherManager.snapshot?.upcomingHours.isEmpty == false else { return false }
        return (1...2).contains(liveNowItems(items).count)
    }

    @ViewBuilder
    private func dashboardNowPane(now: Date) -> some View {
        let items = nowItems(now: now)
        let weather = settings.weatherEnabled ? weatherManager.snapshot : nil
        let isQuiet = isNowPaneQuiet(items)
        let fitsBoth = showsAgendaAndForecast(items)

        if let weather, !weather.upcomingHours.isEmpty, isQuiet || (showsForecast && !fitsBoth) {
            forecastPane(weather, isWide: isMediaQuiet)
        } else if let weather, fitsBoth {
            HStack(spacing: 10) {
                VStack(spacing: 6) {
                    ForEach(liveNowItems(items), id: \.self) { item in
                        nowRow(item, now: now)
                    }
                }
                forecastPane(weather, isWide: false)
                    .frame(width: 246)
            }
            .transition(.opacity)
        } else if isMediaQuiet, items.count > 1 {
            let shown = Array(items.prefix(4))
            HStack(spacing: 8) {
                ForEach([0, 1], id: \.self) { column in
                    VStack(spacing: 6) {
                        ForEach(Array(shown.enumerated()).filter { $0.offset % 2 == column }.map(\.element), id: \.self) { item in
                            nowRow(item, now: now)
                        }
                    }
                }
            }
            .transition(.opacity)
        } else if items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 17, weight: .light))
                Text(localized("Şu an her şey sakin", "All quiet right now"))
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(primaryColor.opacity(0.42))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 6) {
                ForEach(Array(items.prefix(2)), id: \.self) { item in
                    nowRow(item, now: now)
                }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func nowRow(_ item: NowItem, now: Date) -> some View {
        switch item {
        case let .permission(permission):
            nowRowCard(
                title: agentRequestTitle(permission),
                subtitle: agentRequestKind(permission) + " · \(permission.project)",
                help: localized("Ajanları aç", "Open agents"),
                action: { selectDashboardSection(.agents) },
                leading: { agentGlyph(permission.source, state: .waiting, size: 26) }
            )
        case let .agent(session):
            nowRowCard(
                title: session.project,
                subtitle: session.state == .waiting
                    ? localized("\(session.source.name) seni bekliyor", "\(session.source.name) is waiting for you")
                    : localized("\(session.source.name) çalışıyor", "\(session.source.name) is working"),
                help: localized("Ajanları aç", "Open agents"),
                action: { selectDashboardSection(.agents) },
                leading: { agentGlyph(session.source, state: session.state, size: 26) }
            )
        case .timer:
            let label = focusTimerManager.mode == .timer
                ? localized("Zamanlayıcı", "Timer")
                : (focusTimerManager.isBreak ? localized("Mola", "Break") : localized("Odak", "Focus"))
            nowRowCard(
                title: focusTimerManager.formattedTime,
                subtitle: focusTimerManager.isRunning ? label : label + localized(" · duraklatıldı", " · paused"),
                monospaced: true,
                help: localized("Zamanlayıcıyı aç", "Open the timer"),
                action: { selectDashboardSection(.timer) },
                leading: { timerMiniRing }
            )
        case let .event(event):
            eventCard(event, now: now, isRoomy: isMediaQuiet)
        case .download:
            let count = downloadMonitor.active.count
            let percent = percentText(Int((downloadMonitor.overallFraction * 100).rounded()))
            nowRowCard(
                title: count > 1
                    ? localized("\(count) dosya iniyor", "\(count) downloads")
                    : (downloadMonitor.active.first?.name ?? ""),
                subtitle: localized("İndiriliyor · \(percent)", "Downloading · \(percent)"),
                help: localized("İndirilenler'i aç", "Open Downloads"),
                action: {
                    if let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                        NSWorkspace.shared.open(folder)
                    }
                },
                leading: { downloadMiniRing }
            )
        case let .notification(item):
            let unread = notificationMonitor.unreadCount
            nowRowCard(
                title: item.headline,
                subtitle: unread > 1
                    ? localized("\(item.appName) · \(unread) yeni", "\(item.appName) · \(unread) new")
                    : (item.detail.isEmpty ? item.appName : "\(item.appName) · \(item.detail)"),
                help: localized("Bildirimleri aç", "Open notifications"),
                action: { selectDashboardSection(.notifications) },
                leading: { notificationAppIcon(item) }
            )
        case .weather:
            if let weather = weatherManager.snapshot {
                nowRowCard(
                    title: WeatherManager.summary(code: weather.code, turkish: settings.language == .turkish),
                    subtitle: localized(
                        "En yüksek \(Int(weather.high.rounded()))° · En düşük \(Int(weather.low.rounded()))°",
                        "High \(Int(weather.high.rounded()))° · Low \(Int(weather.low.rounded()))°"
                    ),
                    help: localized("Günlük tahmin", "Daily forecast"),
                    action: { withAnimation(.easeInOut(duration: 0.2)) { showsForecast = true } },
                    leading: {
                        Image(systemName: WeatherManager.symbolName(code: weather.code, isDay: weather.isDay))
                            .symbolRenderingMode(.multicolor)
                            .font(.system(size: 15))
                    }
                )
            }
        }
    }

    /// The same row as the calendar's event card, with any leading mark.
    private func nowRowCard<Leading: View>(
        title: String,
        subtitle: String,
        monospaced: Bool = false,
        help: String,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                leading()
                    .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(monospaced
                            ? .system(size: isMediaQuiet ? 13 : 12, weight: .bold).monospacedDigit()
                            : .system(size: isMediaQuiet ? 11.5 : 10, weight: .semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: isMediaQuiet ? 9.5 : 8))
                        .foregroundStyle(primaryColor.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(primaryColor.opacity(0.3))
            }
            .padding(.horizontal, isMediaQuiet ? 11 : 9)
            .frame(minHeight: isMediaQuiet ? 32 : 39, maxHeight: isMediaQuiet ? .infinity : 39)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(primaryColor.opacity(0.075))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// One click each: start or pause the timer, keep the Mac awake, take a
    /// screenshot, put the display to sleep.
    private var dashboardQuickActions: some View {
        HStack(spacing: isMediaQuiet ? 8 : 6) {
            if settings.dashboardFocusTimerEnabled {
                quickActionButton(
                    focusTimerManager.isRunning ? "pause.fill" : "timer",
                    title: focusTimerManager.isRunning ? localized("Duraklat", "Pause") : localized("Zamanlayıcı", "Timer"),
                    label: focusTimerManager.isRunning
                        ? localized("Zamanlayıcıyı duraklat", "Pause the timer")
                        : localized("Zamanlayıcıyı başlat (\(focusTimerManager.formattedTime))", "Start the timer (\(focusTimerManager.formattedTime))"),
                    isOn: focusTimerManager.isRunning,
                    action: focusTimerManager.toggle
                )
            }
            if settings.dashboardKeepAwakeEnabled {
                let isAlwaysAwake = keepAwakeManager.mode == .always
                quickActionButton(
                    isAlwaysAwake ? "infinity" : "cup.and.saucer.fill",
                    title: isAlwaysAwake
                        ? localized("Hep uyanık", "Always awake")
                        : localized("Uyanık Tut", "Keep Awake"),
                    label: keepAwakeLabel,
                    isOn: keepAwakeManager.isActive,
                    alwaysShowsTitle: isAlwaysAwake,
                    action: keepAwakeManager.advance
                )
            }
            quickActionButton(
                "camera.viewfinder",
                title: localized("Ekran görüntüsü", "Screenshot"),
                label: localized("Ekran görüntüsü al", "Take a screenshot"),
                action: openScreenshotTool
            )
            quickActionButton(
                "moon.fill",
                title: localized("Ekranı uyut", "Sleep display"),
                label: localized("Ekranı uyut", "Sleep the display"),
                action: sleepDisplay
            )
        }
    }

    /// What it does now, and what the next press does.
    private var keepAwakeLabel: String {
        switch keepAwakeManager.mode {
        case .off:
            localized("Mac'i ve ekranı uyanık tut", "Keep the Mac and its screen awake")
        case .awake where LidSleep.hasLid:
            localized("Mac uyanık · bir daha bas, kapak kapalıyken de uyanık kalsın", "The Mac is awake · press again to stay awake with the lid closed")
        case .awake:
            localized("Uyanık Tut açık · kapat", "Keep Awake is on · turn off")
        case .always:
            localized("Kapak kapalıyken de uyanık · kapat", "Awake with the lid closed too · turn off")
        }
    }

    private func quickActionButton(
        _ symbol: String,
        title: String,
        label: String,
        isOn: Bool = false,
        alwaysShowsTitle: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let height: CGFloat = isMediaQuiet && layout.hasCameraHousing ? 34 : 30
        // Beside a song there is only room for one title: that button takes
        // the width it needs and the others share the rest.
        let isWidened = alwaysShowsTitle && !isMediaQuiet
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                if isMediaQuiet || isWidened {
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: isWidened, vertical: false)
                }
            }
                .foregroundStyle(isOn ? Color.white : primaryColor.opacity(0.8))
                .padding(.horizontal, isMediaQuiet ? 6 : isWidened ? 9 : 0)
                .frame(maxWidth: isWidened ? nil : .infinity, minHeight: height, maxHeight: height)
                .background(shape.fill(isOn ? accent : primaryColor.opacity(0.075)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// macOS's own capture toolbar (⇧⌘5); the notch gets out of the picture
    /// first. islo. itself never records the screen.
    private func openScreenshotTool() {
        isPinned = false
        setPresentation(.idle)
        let tool = URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NSWorkspace.shared.open(tool)
        }
    }

    private func sleepDisplay() {
        isPinned = false
        setPresentation(.idle)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        try? task.run()
    }

    /// The days, or the hours of the one that was clicked.
    private func forecastPane(_ weather: WeatherSnapshot, isWide: Bool) -> some View {
        WeatherForecastPane(
            weather: weather,
            isWide: isWide,
            selectedDay: $openForecastDay,
            isTurkish: settings.language == .turkish,
            uses12HourClock: uses12HourClock,
            primaryColor: primaryColor,
            rainText: weather.rain.map(rainStartText)
        )
    }

    /// Icon and temperature; the tooltip has the city and the day's range.
    /// Clicking it swaps the agenda for the forecast and back; when
    /// the forecast is there anyway, it's only a label.
    @ViewBuilder
    private var weatherChip: some View {
        if settings.weatherEnabled, let weather = weatherManager.snapshot {
            let items = nowItems(now: Date())
            let isToggle = !weather.upcomingHours.isEmpty && !isNowPaneQuiet(items) && !showsAgendaAndForecast(items)
            Group {
                if isToggle {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showsForecast.toggle()
                            openForecastDay = nil
                        }
                    } label: {
                        weatherChipLabel(weather, isToggle: true)
                            // Easier to hit than the small text it is.
                            .padding(.leading, 14)
                            .padding(.trailing, 12)
                            .padding(.top, 12)
                            .padding(.bottom, 7)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, -14)
                    .padding(.trailing, -12)
                    .padding(.top, -12)
                    .padding(.bottom, -7)
                } else {
                    weatherChipLabel(weather, isToggle: false)
                }
            }
            .help(
                weather.locationName + " · "
                    + WeatherManager.summary(code: weather.code, turkish: settings.language == .turkish)
                    + localized(" · En yüksek \(Int(weather.high.rounded()))° · En düşük \(Int(weather.low.rounded()))°",
                                " · High \(Int(weather.high.rounded()))° · Low \(Int(weather.low.rounded()))°")
            )
            .transition(.opacity)
        }
    }

    private func weatherChipLabel(_ weather: WeatherSnapshot, isToggle: Bool) -> some View {
        HStack(spacing: 4) {
            if isMediaQuiet {
                Text(WeatherManager.summary(code: weather.code, turkish: settings.language == .turkish))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(primaryColor.opacity(0.5))
            }
            if let rain = weather.rain {
                Image(systemName: rain.isSnow ? "snowflake" : "umbrella.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color(red: 0.45, green: 0.72, blue: 1))
            }
            Image(systemName: WeatherManager.symbolName(code: weather.code, isDay: weather.isDay))
                .symbolRenderingMode(.multicolor)
                .font(.system(size: 11))
            Text("\(Int(weather.temperature.rounded()))°")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(primaryColor)
            if isToggle {
                Image(systemName: showsForecast ? "chevron.up" : "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(primaryColor.opacity(0.4))
            }
        }
        .contentShape(Rectangle())
    }

    /// Two stacked cards: the next event and the one after it, or a way to
    /// connect the calendar when islo. can't read it yet.
    @ViewBuilder
    private func calendarSummaryCards(now: Date, separatorTitle: String?) -> some View {
        let events = settings.calendarEnabled && calendarManager.authorization == .granted
            ? Array(calendarManager.agenda(at: now).prefix(2))
            : []

        if settings.calendarEnabled, calendarManager.authorization == .notAsked {
            dashboardSummaryCard(
                icon: "calendar.badge.plus",
                title: localized("Takvimini bağla", "Connect your calendar"),
                subtitle: localized("Sıradaki etkinliğin burada görünsün", "See your next event here"),
                action: calendarManager.requestAccess
            )
        } else if settings.calendarEnabled, calendarManager.authorization == .missing {
            dashboardSummaryCard(
                icon: "calendar.badge.exclamationmark",
                title: localized("Takvim izni kapalı", "Calendar access is off"),
                subtitle: localized("Sistem Ayarları'ndan izin ver", "Allow it in System Settings"),
                action: calendarManager.openPrivacySettings
            )
        } else if let first = events.first {
            eventCard(first, now: now)
        } else {
            dashboardSummaryCard(
                icon: "calendar.badge.checkmark",
                title: localized("Bugün için hazırsın", "You're clear for today"),
                subtitle: localized("Takvimi aç", "Open Calendar"),
                action: openCalendar
            )
        }

        if let separatorTitle {
            Text(separatorTitle)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(primaryColor.opacity(0.4))
        }

        if events.count > 1 {
            eventCard(events[1], now: now)
        } else {
            dashboardSummaryCard(
                icon: "plus",
                title: localized("Yeni etkinlik", "New event"),
                subtitle: localized("Takvim'de oluştur", "Create in Calendar"),
                action: openCalendar
            )
        }
    }

    /// An event row: calendar colour, title, when, and Join for video calls.
    private func eventCard(_ event: CalendarEventInfo, now: Date, isRoomy: Bool = false) -> some View {
        Button {
            calendarManager.join(event)
        } label: {
            HStack(spacing: 8) {
                Capsule()
                    .fill(Color(nsColor: event.color))
                    .frame(width: 3.5, height: 25)

                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title)
                        .font(.system(size: isRoomy ? 11.5 : 10, weight: .semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    Text(eventTimeText(event, now: now))
                        .font(.system(size: isRoomy ? 9.5 : 8))
                        .foregroundStyle(event.isOngoing(at: now) && !event.isAllDay ? accent : primaryColor.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if event.joinURL != nil {
                    Text(localized("Katıl", "Join"))
                        .font(.system(size: isRoomy ? 10.5 : 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, isRoomy ? 11 : 9)
                        .frame(height: isRoomy ? 24 : 20)
                        .background(Capsule().fill(Color.green.opacity(0.85)))
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(primaryColor.opacity(0.3))
                }
            }
            .padding(.horizontal, isRoomy ? 11 : 9)
            .frame(minHeight: isRoomy ? 32 : 39, maxHeight: isRoomy ? .infinity : 39)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(primaryColor.opacity(0.075))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(event.joinURL != nil ? localized("Toplantıya katıl", "Join the meeting") : event.title)
    }

    private func eventTimeText(_ event: CalendarEventInfo, now: Date) -> String {
        if event.isAllDay { return localized("Tüm gün", "All day") }
        if event.isOngoing(at: now) {
            return localized("Şimdi · bitiş \(dashboardTime(event.end))", "Now · until \(dashboardTime(event.end))")
        }
        let minutes = Int(ceil(event.start.timeIntervalSince(now) / 60))
        if minutes <= 60 {
            return localized("\(minutes) dk sonra · \(dashboardTime(event.start))", "In \(minutes) min · \(dashboardTime(event.start))")
        }
        if Calendar.current.isDateInToday(event.start) {
            return "\(dashboardTime(event.start)) – \(dashboardTime(event.end))"
        }
        if Calendar.current.isDateInTomorrow(event.start) {
            return localized("Yarın \(dashboardTime(event.start))", "Tomorrow \(dashboardTime(event.start))")
        }
        return formatted(event.start, template: uses12HourClock ? "EEEhmma" : "EEEHHmm")
    }

    // MARK: Calendar

    private var dashboardCalendarSection: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 14) {
                dashboardCard {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dashboardWeekday(context.date).uppercased(with: interfaceLocale))
                            .font(.system(size: 10, weight: .bold))
                            .tracking(1.2)
                            .foregroundStyle(Color.red.opacity(0.85))
                        Text(formatted(context.date, template: "d"))
                            .font(.system(size: 50, weight: .bold, design: .rounded))
                            .foregroundStyle(primaryColor)
                        Text(formatted(context.date, template: "MMMMyyyy"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(primaryColor.opacity(0.6))
                        Spacer(minLength: 0)
                        Text(dashboardTime(context.date))
                            .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(primaryColor.opacity(0.85))
                    }
                }
                .frame(width: 190)

                dashboardCard {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionLabel(localized("Bu hafta", "This week"))
                        weekStrip(for: context.date)
                        Spacer(minLength: 0)
                        HStack(spacing: 10) {
                            calendarSummaryCards(now: context.date, separatorTitle: nil)
                        }
                    }
                }
            }
        }
    }

    private func weekStrip(for date: Date) -> some View {
        let calendar = Calendar.current
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        let days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }

        return HStack(spacing: 6) {
            ForEach(days, id: \.self) { day in
                let isToday = calendar.isDate(day, inSameDayAs: date)
                VStack(spacing: 4) {
                    Text(formatted(day, template: "EEE"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isToday ? Color.white : primaryColor.opacity(0.45))
                    Text("\(calendar.component(.day, from: day))")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(isToday ? Color.white : primaryColor.opacity(0.8))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isToday ? accent : primaryColor.opacity(0.05))
                )
            }
        }
    }

    /// The Mac's own clock setting; Turkish always reads 24 hours.
    private var uses12HourClock: Bool {
        settings.language != .turkish
            && DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .autoupdatingCurrent)?.contains("a") == true
    }

    private func formatted(_ date: Date, template: String) -> String {
        ViewCache.formatter(template + "-" + (settings.language == .turkish ? "tr" : "en")) {
            $0.locale = Locale(identifier: settings.language == .turkish ? "tr_TR" : "en_US")
            $0.setLocalizedDateFormatFromTemplate(template)
        }.string(from: date)
    }

    // MARK: Timer

    private var dashboardTimerSection: some View {
        HStack(spacing: 14) {
            dashboardCard { dashboardFocusPane }
            dashboardCard { focusStatsPane }
                .frame(width: 200)
        }
    }

    /// Shared by the Timer tab and the Home focus widget, so every row
    /// falls back to a slimmer version when the card is narrow.
    private var dashboardFocusPane: some View {
        HStack(spacing: 20) {
            // A fixed size, so the stack hands the rest of the width to the
            // controls instead of splitting it with the dial.
            focusDial
                .frame(width: 138, height: 138)

            VStack(alignment: .leading, spacing: 0) {
                focusModeSwitch
                Spacer(minLength: 6)
                focusDurationEditor
                Spacer(minLength: 6)
                focusControls
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear(perform: focusTimerManager.loadTodayStats)
    }

    /// A watch-style dial. In Timer mode it doubles as a kitchen timer:
    /// drag around it to set up to an hour.
    private var focusDial: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            let fraction = focusTimerManager.dialFraction
            let canSet = focusTimerManager.mode == .timer && !focusTimerManager.isRunning

            ZStack {
                dialTicks

                ZStack {
                    Circle()
                        .stroke(primaryColor.opacity(0.08), lineWidth: 9)
                    Circle()
                        .trim(from: 0, to: max(fraction, 0.002))
                        .stroke(
                            AngularGradient(
                                colors: [accent.opacity(0.45), accent],
                                center: .center,
                                startAngle: .degrees(0),
                                endAngle: .degrees(360 * max(fraction, 0.02))
                            ),
                            style: StrokeStyle(lineWidth: 9, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .shadow(color: accent.opacity(0.45), radius: 6)
                    if fraction > 0.004 {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 5, height: 5)
                            .offset(y: -(side - 20) / 2)
                            .rotationEffect(.degrees(360 * fraction))
                    }
                }
                .padding(10)
                .animation(.linear(duration: 0.25), value: fraction)

                VStack(spacing: 3) {
                    Text(focusTimerManager.formattedTime)
                        .font(.system(size: side * 0.19, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(primaryColor)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(focusTimerManager.isRunning ? accent : primaryColor.opacity(0.35))
                            .frame(width: 5, height: 5)
                        Text(focusPhaseLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(primaryColor.opacity(0.55))
                    }
                    if canSet {
                        Text(localized("Halkayı çevir", "Turn the dial"))
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(primaryColor.opacity(0.35))
                    }
                }
                .padding(.horizontal, 22)
            }
            .frame(width: side, height: side)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard canSet else { return }
                        setTimerFromDial(gesture.location, side: side)
                    }
                    .onEnded { _ in
                        guard canSet else { return }
                        updateInteraction(false)
                    }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .combine)
    }

    private var dialTicks: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 1
            for index in 0..<60 {
                let isMajor = index % 5 == 0
                let length: CGFloat = isMajor ? 5 : 2.5
                let angle = Double(index) / 60 * 2 * .pi
                var tick = Path()
                tick.move(to: CGPoint(
                    x: center.x + CGFloat(sin(angle)) * radius,
                    y: center.y - CGFloat(cos(angle)) * radius
                ))
                tick.addLine(to: CGPoint(
                    x: center.x + CGFloat(sin(angle)) * (radius - length),
                    y: center.y - CGFloat(cos(angle)) * (radius - length)
                ))
                context.stroke(
                    tick,
                    with: .color(primaryColor.opacity(isMajor ? 0.32 : 0.13)),
                    style: StrokeStyle(lineWidth: isMajor ? 1.5 : 1, lineCap: .round)
                )
            }
        }
        .accessibilityHidden(true)
    }

    private func setTimerFromDial(_ location: CGPoint, side: CGFloat) {
        let dx = location.x - side / 2
        let dy = location.y - side / 2
        // The very middle has no clear direction.
        guard hypot(dx, dy) > side * 0.22 else { return }
        var angle = atan2(Double(dx), Double(-dy))
        if angle < 0 { angle += 2 * .pi }
        var minutes = Int((angle / (2 * .pi) * 60).rounded())
        if minutes == 0 { minutes = 60 }
        updateInteraction(true)
        guard minutes != focusTimerManager.timerMinutes else { return }
        focusTimerManager.timerMinutes = minutes
        if minutes % 5 == 0 {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private var focusPhaseLabel: String {
        switch focusTimerManager.mode {
        case .timer: localized("Zamanlayıcı", "Timer")
        case .pomodoro:
            focusTimerManager.isBreak ? localized("Mola", "Break") : localized("Odak", "Focus")
        }
    }

    /// A capsule switch in the notch's own style instead of a system control.
    private var focusModeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(FocusTimerMode.allCases) { mode in
                let isSelected = focusTimerManager.mode == mode
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        focusTimerManager.mode = mode
                    }
                } label: {
                    Text(mode == .timer ? localized("Zamanlayıcı", "Timer") : "Pomodoro")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.black : primaryColor.opacity(0.65))
                        .padding(.horizontal, 13)
                        .frame(height: 26)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.white)
                                    .matchedGeometryEffect(id: "focusMode", in: navigationNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                // Switching resets the countdown; not by accident mid-session.
                .disabled(focusTimerManager.isRunning && !isSelected)
                .opacity(focusTimerManager.isRunning && !isSelected ? 0.4 : 1)
                .help(focusTimerManager.isRunning && !isSelected
                      ? localized("Değiştirmek için önce sayacı duraklat", "Pause the countdown to switch")
                      : "")
            }
        }
        .padding(3)
        .background(Capsule().fill(primaryColor.opacity(0.08)))
    }

    @ViewBuilder
    private var focusDurationEditor: some View {
        if focusTimerManager.mode == .timer {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    timerStepper
                    timerPresets([5, 10, 15, 25, 45, 60])
                }
                HStack(spacing: 10) {
                    timerStepper
                    timerPresets([5, 15, 25, 45])
                }
                HStack(spacing: 10) {
                    timerStepper
                    timerPresets([15, 25])
                }
                timerStepper
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    labeledStepper(localized("Odak", "Focus"), value: focusTimerManager.focusMinutes, range: FocusTimerManager.focusRange) {
                        focusTimerManager.focusMinutes = $0
                    }
                    labeledStepper(localized("Mola", "Break"), value: focusTimerManager.breakMinutes, range: FocusTimerManager.breakRange) {
                        focusTimerManager.breakMinutes = $0
                    }
                }
                pomodoroPhases
            }
        }
    }

    private var timerStepper: some View {
        minuteStepper(value: focusTimerManager.timerMinutes, range: FocusTimerManager.timerRange) {
            focusTimerManager.timerMinutes = $0
        }
    }

    private func labeledStepper(
        _ title: String,
        value: Int,
        range: ClosedRange<Int>,
        set: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 7) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.55))
            minuteStepper(value: value, range: range, name: title, set: set)
        }
    }

    /// −/+ around the length: single minutes up to 10, then fives.
    private func minuteStepper(
        value: Int,
        range: ClosedRange<Int>,
        name: String? = nil,
        set: @escaping (Int) -> Void
    ) -> some View {
        let isLocked = focusTimerManager.isRunning
        let decrease = name.map { localized("\($0) süresini azalt", "Shorten \($0.lowercased())") } ?? localized("Süreyi azalt", "Shorten")
        let increase = name.map { localized("\($0) süresini artır", "Lengthen \($0.lowercased())") } ?? localized("Süreyi artır", "Lengthen")

        return HStack(spacing: 2) {
            stepperButton("minus", label: decrease, isEnabled: !isLocked && value > range.lowerBound) {
                set(FocusTimerManager.steppedMinutes(value, up: false, range: range))
            }
            Text(minutesText(value))
                .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(primaryColor.opacity(isLocked ? 0.5 : 1))
                .lineLimit(1)
                .frame(minWidth: 50)
            stepperButton("plus", label: increase, isEnabled: !isLocked && value < range.upperBound) {
                set(FocusTimerManager.steppedMinutes(value, up: true, range: range))
            }
        }
        .padding(3)
        .background(Capsule().fill(primaryColor.opacity(0.07)))
        .fixedSize()
    }

    private func stepperButton(
        _ symbol: String,
        label: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(primaryColor.opacity(isEnabled ? 0.85 : 0.25))
                .frame(width: 26, height: 26)
                .background(Circle().fill(primaryColor.opacity(isEnabled ? 0.1 : 0.04)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(label)
        .accessibilityLabel(Text(label))
    }

    private func minutesText(_ minutes: Int) -> String {
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return localized("\(minutes) dk", "\(minutes) min") }
        if rest == 0 { return localized("\(hours) sa", "\(hours) h") }
        return localized("\(hours) sa \(rest) dk", "\(hours) h \(rest) min")
    }

    private func timerPresets(_ presets: [Int]) -> some View {
        HStack(spacing: 5) {
            ForEach(presets, id: \.self) { minutes in
                let isSelected = focusTimerManager.timerMinutes == minutes
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        focusTimerManager.timerMinutes = minutes
                    }
                } label: {
                    Text(minutes == 60 ? localized("1 sa", "1 h") : "\(minutes)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(isSelected ? accent : primaryColor.opacity(0.7))
                        .frame(minWidth: 30)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .background(Capsule().fill(isSelected ? accent.opacity(0.16) : primaryColor.opacity(0.06)))
                        .overlay(Capsule().strokeBorder(isSelected ? accent.opacity(0.6) : Color.clear, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(focusTimerManager.isRunning)
                .opacity(focusTimerManager.isRunning ? 0.45 : 1)
                .help(minutesText(minutes))
            }
        }
        .fixedSize()
    }

    private var pomodoroPhases: some View {
        HStack(spacing: 6) {
            phaseChip(localized("Odak · \(focusTimerManager.focusMinutes) dk", "Focus · \(focusTimerManager.focusMinutes) min"), isActive: !focusTimerManager.isBreak)
            phaseChip(localized("Mola · \(focusTimerManager.breakMinutes) dk", "Break · \(focusTimerManager.breakMinutes) min"), isActive: focusTimerManager.isBreak)
        }
        .fixedSize()
    }

    private func phaseChip(_ title: String, isActive: Bool) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isActive ? accent : primaryColor.opacity(0.5))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(isActive ? accent.opacity(0.16) : primaryColor.opacity(0.06)))
    }

    private var focusControls: some View {
        HStack(spacing: 10) {
            roundIconButton(
                focusTimerManager.isRunning ? "pause.fill" : "play.fill",
                label: focusTimerManager.isRunning ? localized("Duraklat", "Pause") : localized("Başlat", "Start"),
                filled: true,
                size: 42,
                action: focusTimerManager.toggle
            )
            roundIconButton(
                "arrow.counterclockwise",
                label: localized("Sıfırla", "Reset"),
                size: 32,
                action: focusTimerManager.reset
            )
            if focusTimerManager.mode == .pomodoro {
                roundIconButton(
                    "forward.end.fill",
                    label: localized("Sonraki aşama", "Next phase"),
                    size: 32,
                    action: focusTimerManager.skipPhase
                )
            }
        }
    }

    /// The right-hand card in the Timer tab: today's focus and what's next.
    private var focusStatsPane: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            VStack(alignment: .leading, spacing: 0) {
                Text(localized("BUGÜN", "TODAY"))
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(accent)

                Text(focusTotalText(focusTimerManager.todayFocusSeconds))
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(primaryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.top, 2)

                Text(localized("odaklandın", "of focus"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(primaryColor.opacity(0.5))

                HStack(spacing: 4) {
                    ForEach(0..<FocusTimerManager.sessionsPerRound, id: \.self) { index in
                        Capsule()
                            .fill(index < focusTimerManager.sessionsInRound ? accent : primaryColor.opacity(0.12))
                            .frame(height: 5)
                    }
                }
                .padding(.top, 10)

                Text(localized("\(focusTimerManager.todaySessions) seans tamamlandı", focusTimerManager.todaySessions == 1 ? "1 session done" : "\(focusTimerManager.todaySessions) sessions done"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(primaryColor.opacity(0.5))
                    .padding(.top, 5)

                Spacer(minLength: 8)

                focusInfoRow(
                    icon: "flag.checkered",
                    title: focusTimerManager.isRunning ? localized("Bitiş", "Ends") : localized("Şimdi başlarsan", "If you start now"),
                    value: dashboardTime(context.date.addingTimeInterval(TimeInterval(focusTimerManager.remainingSeconds)))
                )
                if focusTimerManager.mode == .pomodoro {
                    focusInfoRow(
                        icon: focusTimerManager.isBreak ? "brain.head.profile" : "cup.and.saucer.fill",
                        title: localized("Sıradaki", "Up next"),
                        value: focusTimerManager.isBreak
                            ? localized("\(focusTimerManager.focusMinutes) dk odak", "\(focusTimerManager.focusMinutes) min focus")
                            : localized("\(focusTimerManager.breakMinutes) dk mola", "\(focusTimerManager.breakMinutes) min break")
                    )
                    .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func focusInfoRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 20, height: 20)
                .background(Circle().fill(accent.opacity(0.13)))
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(primaryColor.opacity(0.55))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(primaryColor)
                .lineLimit(1)
        }
    }

    private func focusTotalText(_ seconds: Int) -> String {
        let minutes = seconds / 60
        return minutes < 60
            ? localized("\(minutes) dk", "\(minutes) min")
            : minutesText(minutes)
    }

    // MARK: Shortcuts

    /// The user's pinned Shortcuts as tiles; the last tile edits the list.
    private var dashboardShortcutsSection: some View {
        let known = Set(shortcutsManager.available)
        let favorites = settings.shortcutFavorites.filter { known.isEmpty || known.contains($0) }.prefix(7)
        return dashboardCard {
            if favorites.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bolt.circle")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(accent)
                    Text(localized("Sık kullandığın kısayolları buraya sabitle.", "Pin the Shortcuts you use most here."))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(primaryColor)
                    Text(localized("Kısayollar uygulamasındaki her şey tek tıkla çentikten çalışır.", "Anything in the Shortcuts app, one click away in the notch."))
                        .font(.system(size: 10))
                        .foregroundStyle(primaryColor.opacity(0.5))
                    HStack(spacing: 8) {
                        shortcutsPillButton(localized("Kısayol seç", "Pick shortcuts"), filled: true, action: openShortcutSettings)
                        shortcutsPillButton(localized("Kısayollar'ı aç", "Open Shortcuts"), filled: false, action: shortcutsManager.openShortcutsApp)
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(Array(favorites), id: \.self) { name in
                        shortcutTile(name)
                    }
                    shortcutEditTile
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .onAppear { if shortcutsManager.available.isEmpty { shortcutsManager.reload() } }
    }

    private func shortcutTile(_ name: String) -> some View {
        let state = shortcutsManager.states[name]
        let tint = shortcutTint(name)
        return Button {
            shortcutsManager.run(name)
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(LinearGradient(colors: [tint, tint.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    switch state {
                    case .running:
                        ProgressView().controlSize(.small).tint(.white)
                    case .succeeded:
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                    case .failed:
                        Image(systemName: "xmark").font(.system(size: 12, weight: .bold))
                    case nil:
                        Image(systemName: "bolt.fill").font(.system(size: 12, weight: .bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)

                Text(name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(primaryColor)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(primaryColor.opacity(state == .running ? 0.12 : 0.07)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(Text(localized("Kısayolu çalıştır: \(name)", "Run shortcut: \(name)")))
    }

    private var shortcutEditTile: some View {
        Button(action: openShortcutSettings) {
            HStack(spacing: 9) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(primaryColor.opacity(0.7))
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(primaryColor.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                Text(localized("Düzenle", "Edit"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(primaryColor.opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(primaryColor.opacity(0.1), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func shortcutsPillButton(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(filled ? Color.white : primaryColor.opacity(0.8))
                .padding(.horizontal, 13)
                .frame(height: 26)
                .background(Capsule().fill(filled ? accent : primaryColor.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// A steady colour per shortcut, like the Shortcuts app's tiles.
    private func shortcutTint(_ name: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.36, green: 0.55, blue: 1), Color(red: 0.62, green: 0.42, blue: 0.98),
            Color(red: 1, green: 0.45, blue: 0.62), Color(red: 1, green: 0.62, blue: 0.25),
            Color(red: 0.25, green: 0.78, blue: 0.55), Color(red: 0.2, green: 0.72, blue: 0.9)
        ]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }

    private func openShortcutSettings() {
        NotificationCenter.default.post(
            name: .isloShowSettings,
            object: nil,
            userInfo: ["feature": "shortcuts"]
        )
    }

    // MARK: Agents

    private var dashboardAgentsSection: some View {
        HStack(spacing: 14) {
            dashboardCard {
                VStack(alignment: .leading, spacing: 0) {
                    sectionLabel(localized("Ajanlar", "Agents"))
                    Spacer(minLength: 6)
                    Text("\(agentHub.workingCount)")
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .foregroundStyle(primaryColor)
                    Text(localized("çalışıyor", "working"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(primaryColor.opacity(0.6))
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(agentHub.waitingCount > 0 ? Color.orange : primaryColor.opacity(0.25))
                            .frame(width: 7, height: 7)
                        Text(agentHub.waitingCount > 0
                             ? localized("\(agentHub.waitingCount) tanesi seni bekliyor", "\(agentHub.waitingCount) waiting for you")
                             : localized("Bekleyen yok", "None waiting"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(agentHub.waitingCount > 0 ? Color.orange : primaryColor.opacity(0.5))
                            .lineLimit(1)
                    }
                }
            }
            .frame(width: 190)

            dashboardCard {
                if agentHub.sessions.isEmpty {
                    VStack(spacing: 9) {
                        Image(systemName: "terminal")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(accent)
                        Text(localized("Claude Code ya da Codex'te bir iş başlat.", "Start something in Claude Code or Codex."))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(primaryColor)
                        Text(localized("Bitince haber verir, izin isterse buradan yanıtlarsın.", "It tells you when it's done, and you answer its permission requests here."))
                            .font(.system(size: 10))
                            .foregroundStyle(primaryColor.opacity(0.5))
                            .multilineTextAlignment(.center)
                        shortcutsPillButton(localized("Bağlantıyı kur", "Connect"), filled: true) {
                            NotificationCenter.default.post(name: .isloShowSettings, object: nil, userInfo: ["feature": "agents"])
                        }
                        .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            sectionLabel(localized("Oturumlar", "Sessions"))
                            Spacer()
                            if agentHub.sessions.contains(where: { $0.state == .finished || $0.state == .idle }) {
                                roundIconButton("xmark", label: localized("Bitenleri kaldır", "Remove finished"), size: 22) {
                                    withAnimation(.easeOut(duration: 0.18)) { agentHub.clearFinished() }
                                }
                            }
                        }
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(agentHub.pending) { permission in
                                    agentPermissionRow(permission)
                                }
                                ForEach(agentHub.sessions) { session in
                                    agentSessionRow(session)
                                }
                            }
                        }
                        .scrollIndicators(.never)
                    }
                }
            }
        }
    }

    private func agentSessionRow(_ session: AgentSession) -> some View {
        Button {
            agentHub.focus(sessionID: session.id)
        } label: {
            HStack(spacing: 10) {
                agentGlyph(session.source, state: session.state, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(session.project)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(primaryColor)
                            .lineLimit(1)
                        Text(session.source.name)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(primaryColor.opacity(0.4))
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(agentStateText(session, now: context.date))
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(session.state == .waiting ? Color.orange : primaryColor.opacity(0.55))
                            .lineLimit(1)
                    }
                    if session.state == .finished, !session.note.isEmpty {
                        Text(session.note)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(primaryColor.opacity(0.82))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(primaryColor.opacity(0.3))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(primaryColor.opacity(0.07)))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(session.cwd)
    }

    /// "Claude izin istiyor" or, for a question, "Claude soru soruyor".
    private func agentRequestKind(_ permission: AgentPermission) -> String {
        permission.questions.isEmpty
            ? localized("\(permission.source.name) izin istiyor", "\(permission.source.name) asks permission")
            : localized("\(permission.source.name) soru soruyor", "\(permission.source.name) has a question")
    }

    /// The command or file for a permission; the question itself for a
    /// question, never the tool's raw input.
    private func agentRequestTitle(_ permission: AgentPermission) -> String {
        if let question = permission.questions.first {
            let more = permission.questions.count > 1 ? " (+\(permission.questions.count - 1))" : ""
            return question.text + more
        }
        return permission.detail.isEmpty ? permission.tool : "\(permission.tool) · \(permission.detail)"
    }

    private func agentPermissionRow(_ permission: AgentPermission) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(agentRequestKind(permission) + " · \(permission.project)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(primaryColor)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            if permission.questions.isEmpty {
                agentCommandText(permission)
                HStack(spacing: 6) {
                    agentAnswerButtons(permission)
                    Spacer(minLength: 0)
                }
            } else {
                agentQuestionView(permission)
            }
        }
        .padding(10)
        .background(shape.fill(Color.orange.opacity(0.1)))
        .overlay(shape.strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.8))
    }

    /// The whole of what would run, so "Allow" is never a blind click.
    private func agentCommandText(_ permission: AgentPermission) -> some View {
        (Text(permission.tool + (permission.detail.isEmpty ? "" : "  "))
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.white.opacity(0.6))
         + Text(permission.detail)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundColor(.white.opacity(0.92)))
            .lineLimit(3)
            .truncationMode(.middle)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(permission.detail)
    }

    /// A request that has only just taken the notch isn't answered by a
    /// click that was meant for what was there before.
    private var isAnswerSettled: Bool {
        !isCommandEchoVisible || Date().timeIntervalSince(echoShownAt) > 0.6
    }

    @ViewBuilder
    private func agentAnswerButtons(_ permission: AgentPermission) -> some View {
        Button {
            guard isAnswerSettled else { return }
            agentHub.resolve(permission, allow: true)
            if isCommandEchoVisible { dismissEcho() }
        } label: {
            Text(localized("İzin ver", "Allow"))
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 13)
                .frame(height: 23)
                .background(Capsule().fill(Color.white))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        Button {
            guard isAnswerSettled else { return }
            agentHub.resolve(permission, allow: false)
            if isCommandEchoVisible { dismissEcho() }
        } label: {
            Text(localized("Reddet", "Deny"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 23)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        Button {
            sendToTerminal(permission)
        } label: {
            Text(localized("Terminalde aç", "Open terminal"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 10)
                .frame(height: 23)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The agent's question with its choices as buttons; a question in
    /// several parts is asked one part at a time.
    /// "12:05" under an hour, "1:12:05" past it.
    private func agentClock(_ seconds: Int) -> String {
        seconds >= 3_600
            ? String(format: "%d:%02d:%02d", seconds / 3_600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func agentQuestionView(_ permission: AgentPermission) -> some View {
        let picked = agentAnswers[permission.id] ?? []
        let index = min(picked.count, permission.questions.count - 1)
        let question = permission.questions[index]
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if permission.questions.count > 1 {
                    Text("\(index + 1)/\(permission.questions.count)")
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.5))
                }
                Text(question.text)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(question.text)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { position, option in
                        Button {
                            guard isAnswerSettled else { return }
                            let answers = picked + [option]
                            if answers.count == permission.questions.count {
                                agentHub.answer(permission, with: answers)
                                if isCommandEchoVisible { dismissEcho() }
                            } else {
                                agentAnswers[permission.id] = answers
                            }
                        } label: {
                            Text(option)
                                .font(.system(size: 10.5, weight: position == 0 ? .bold : .semibold))
                                .foregroundStyle(position == 0 ? Color.black : Color.white)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(height: 23)
                                .background(Capsule().fill(position == 0 ? Color.white : Color.white.opacity(0.14)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button { sendToTerminal(permission) } label: {
                        Text(localized("Terminalde aç", "Open terminal"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal, 8)
                            .frame(height: 23)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .scrollIndicators(.never)
        }
    }

    /// The user would rather answer where the agent runs.
    private func sendToTerminal(_ permission: AgentPermission) {
        snoozedPermissions.insert(permission.id)
        agentHub.handBack(permission)
        agentHub.focus(sessionID: permission.sessionID)
        if isCommandEchoVisible { dismissEcho() }
    }

    /// A call or AirDrop still waiting returns once the notch is free.
    private func reofferRequest() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard settings.dashboardNotificationsEnabled, presentation == .idle, !isCommandEchoVisible,
                  let request = notificationMonitor.liveRequest else { return }
            commandEchoManager.showRequest(request)
        }
    }

    /// Puts the oldest unanswered request back in the closed notch.
    private func reofferPermission() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard settings.agentsEnabled, presentation == .idle, !isCommandEchoVisible,
                  let permission = agentHub.pending.first(where: { !snoozedPermissions.contains($0.id) }) else { return }
            commandEchoManager.showAgent(.permission(permission))
        }
    }

    private func agentStateText(_ session: AgentSession, now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(session.since)))
        let clock = agentClock(elapsed)
        switch session.state {
        case .working: return localized("Çalışıyor · \(clock)", "Working · \(clock)")
        case .waiting: return localized("Seni bekliyor", "Waiting for you") + (session.note.isEmpty ? "" : " · \(session.note)")
        case .finished: return ([localized("Bitti · \(relativeTime(session.since))", "Finished · \(relativeTime(session.since))")] + agentWorkFacts(session)).joined(separator: " · ")
        case .idle: return localized("Hazır", "Ready")
        }
    }

    /// "12 dk sürdü", "3 dosya değişti": what is known of a finished turn.
    private func agentWorkFacts(_ session: AgentSession) -> [String] {
        guard let work = session.work else { return [] }
        var facts: [String] = []
        if let seconds = work.seconds {
            let time = agentDuration(seconds)
            facts.append(localized("\(time) sürdü", "took \(time)"))
        }
        if work.changedFiles > 0 {
            facts.append(localized("\(work.changedFiles) dosya değişti", "\(work.changedFiles) file\(work.changedFiles == 1 ? "" : "s") changed"))
        }
        return facts
    }

    /// "40 sn", "12 dk", "1 sa 5 dk".
    private func agentDuration(_ seconds: Int) -> String {
        if seconds < 60 { return localized("\(max(seconds, 1)) sn", "\(max(seconds, 1))s") }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return localized("\(minutes) dk", "\(minutes) min") }
        let rest = minutes % 60
        return localized("\(minutes / 60) sa", "\(minutes / 60)h") + (rest == 0 ? "" : localized(" \(rest) dk", " \(rest)m"))
    }

    /// The agent's mark in a tile whose colour says how it is doing.
    private func agentGlyph(_ source: AgentSource, state: AgentState, size: CGFloat) -> some View {
        let tint: Color = state == .waiting ? .orange : (state == .finished ? .green : accent)
        return Image(systemName: state == .waiting ? "hand.raised.fill" : (state == .finished ? "checkmark" : (source == .claude ? "sparkle" : "chevron.left.forwardslash.chevron.right")))
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(tint.opacity(0.16)))
    }

    /// Closed notch, left wing: a pulsing mark while an agent works. The
    /// pulse runs in Core Animation; redrawing it in SwiftUI ten times a
    /// second cost CPU for as long as an agent ran.
    private var agentMiniMark: some View {
        let isWaiting = agentHub.waitingCount > 0
        return PulsingSymbol(
            symbol: isWaiting ? "hand.raised.fill" : "sparkle",
            color: NSColor(isWaiting ? Color.orange : accent),
            pointSize: 12,
            pulses: !isWaiting && !isSurfaceConcealed && !reduceMotion
        )
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }

    /// Closed notch, right wing: how long it has been at it, or that it waits.
    @ViewBuilder
    private var agentWingStatus: some View {
        if agentHub.waitingCount > 0 {
            // A word doesn't fit the wing; three dots say "your turn".
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .heavy))
                .foregroundStyle(Color.orange)
        } else if let session = agentHub.sessions.first(where: { $0.state == .working }) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(session.since)))
                Text(agentClock(elapsed))
                    .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
    }

    /// A finished turn with something to say: the start of its answer, how
    /// long it took and how many files it changed.
    private func agentReportHUD(_ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.green)
                    Text(commandEchoTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)
                if layout.hasCameraHousing {
                    Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
                }
                Text(session.project)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 34)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(session.note)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(agentWorkFacts(session).joined(separator: " · "))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(localized("Aç", "Open"))
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 22)
                    .background(Capsule().fill(Color.white))
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            .frame(maxHeight: .infinity)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture {
            agentHub.focus(sessionID: session.id)
            dismissEcho()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .onHover(perform: echoHoverChanged)
    }

    /// "Finished" and "waiting": who, which project, and a way to it.
    private func agentHUD(_ session: AgentSession, isWaiting: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isWaiting ? "hand.raised.fill" : "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isWaiting ? Color.orange : Color.green)
                    .id(displayedEchoRevision)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                VStack(alignment: .leading, spacing: 0) {
                    Text(commandEchoTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(session.project)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)

            if layout.hasCameraHousing {
                Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
            }

            HStack(spacing: 6) {
                let detail = isWaiting ? session.note : agentWorkFacts(session).joined(separator: " · ")
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
                Text(localized("Aç", "Open"))
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 22)
                    .background(Capsule().fill(Color.white))
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            agentHub.focus(sessionID: session.id)
            dismissEcho()
        }
        .onHover(perform: echoHoverChanged)
    }

    /// A permission request: what would run, and the answer.
    private func agentPermissionHUD(_ permission: AgentPermission) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.orange)
                    Text(commandEchoTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)
                if layout.hasCameraHousing {
                    Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
                }
                Text(permission.project)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 34)
            .contentShape(Rectangle())
            .onTapGesture { openDashboard(at: .agents) }

            VStack(alignment: .leading, spacing: 8) {
                if permission.questions.isEmpty {
                    agentCommandText(permission)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.08)))
                    HStack(spacing: 6) {
                        agentAnswerButtons(permission)
                        Spacer(minLength: 0)
                    }
                } else {
                    agentQuestionView(permission)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover(perform: echoHoverChanged)
    }

    // MARK: Shelf

    private var dashboardShelfSection: some View {
        let items = fileShelfManager.items
        let imageCount = items.filter { fileShelfManager.details(for: $0).isImage }.count
        let filtered = items.filter { url in
            switch shelfFilter {
            case .all: true
            case .images: fileShelfManager.details(for: url).isImage
            case .documents: !fileShelfManager.details(for: url).isImage
            }
        }

        return HStack(spacing: 14) {
            dashboardCard {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        sectionLabel(localized("Rafta", "On the shelf"))
                        Spacer()
                        roundIconButton(
                            "xmark",
                            label: localized("Rafı temizle (dosyalar silinmez)", "Clear the shelf (files aren't deleted)")
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) { fileShelfManager.clear() }
                        }
                        .disabled(items.isEmpty)
                        .opacity(items.isEmpty ? 0.35 : 1)
                    }
                    Spacer(minLength: 0)
                    Text("\(items.count)")
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .foregroundStyle(primaryColor)
                    Text(localized("dosya elinin altında", "files within reach"))
                        .font(.system(size: 10))
                        .foregroundStyle(primaryColor.opacity(0.55))
                    Rectangle()
                        .fill(primaryColor.opacity(0.1))
                        .frame(height: 0.5)
                        .padding(.vertical, 8)
                    Text(localized("\(imageCount) görsel · \(items.count - imageCount) belge", "\(imageCount) image\(imageCount == 1 ? "" : "s") · \(items.count - imageCount) document\(items.count - imageCount == 1 ? "" : "s")"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(primaryColor.opacity(0.6))
                }
            }
            .frame(width: 180)

            dashboardCard(padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    if autoClearPicker == .shelf {
                        autoClearChooser($settings.shelfAutoClear)
                    } else {
                        HStack(spacing: 6) {
                            filterChip(localized("Tümü · \(items.count)", "All · \(items.count)"), isSelected: shelfFilter == .all) { shelfFilter = .all }
                            filterChip(localized("Görseller · \(imageCount)", "Images · \(imageCount)"), isSelected: shelfFilter == .images) { shelfFilter = .images }
                            filterChip(localized("Belgeler · \(items.count - imageCount)", "Documents · \(items.count - imageCount)"), isSelected: shelfFilter == .documents) { shelfFilter = .documents }
                            Spacer(minLength: 0)
                            autoClearButton(.shelf, settings.shelfAutoClear)
                        }
                    }

                    if filtered.isEmpty {
                        emptyState(
                            "arrow.down.doc",
                            items.isEmpty
                                ? localized("Dosyaları çentiğe sürükleyip rafa ekle.", "Drag files onto the notch to add them.")
                                : localized("Bu filtrede dosya yok.", "No files in this filter.")
                        )
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 8)], spacing: 8) {
                                ForEach(filtered, id: \.self) { url in
                                    shelfTile(url)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func shelfTile(_ url: URL) -> some View {
        let details = fileShelfManager.details(for: url)
        let tileShape = RoundedRectangle(cornerRadius: 13, style: .continuous)

        return VStack(alignment: .leading, spacing: 5) {
            // The fixed frame sizes the tile; the preview only fills it. A
            // very wide or tall image filling on its own would widen the tile
            // past its grid cell and over its neighbours.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .overlay {
                    if let thumbnail = fileShelfManager.thumbnails[url] {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            primaryColor.opacity(0.06)
                            Image(nsImage: ViewCache.fileIcon(path: url.path))
                                .resizable()
                                .scaledToFit()
                                .padding(8)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            Text(url.lastPathComponent)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
            Text([shelfKindLabel(details.kind), details.byteCount.map(shelfSizeLabel)].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 8))
                .foregroundStyle(primaryColor.opacity(0.45))
                .lineLimit(1)
        }
        .padding(6)
        .background(tileShape.fill(primaryColor.opacity(0.06)))
        .contentShape(tileShape)
        .onDrag { fileShelfManager.dragOut(url) }
        .onTapGesture { fileShelfManager.reveal(url) }
        .help(url.lastPathComponent)
        .contextMenu {
            Button(localized("Aç", "Open")) { NSWorkspace.shared.open(url) }
            Button(localized("AirDrop ile Gönder", "Send via AirDrop")) { fileShelfManager.sendViaAirDrop(url) }
            Button(localized("Finder'da Göster", "Show in Finder")) { fileShelfManager.reveal(url) }
            Divider()
            Button(localized("Raftan Kaldır", "Remove from Shelf")) {
                withAnimation(.easeInOut(duration: 0.2)) { fileShelfManager.remove(url) }
            }
        }
    }

    /// In islo.'s own language, which need not be the Mac's ("bayt"/"byte").
    private func shelfSizeLabel(_ byteCount: Int64) -> String {
        byteCount.formatted(ByteCountFormatStyle(
            style: .file,
            locale: Locale(identifier: settings.language == .turkish ? "tr_TR" : "en_US")
        ))
    }

    private func shelfKindLabel(_ kind: String) -> String {
        switch kind {
        case "image": localized("Görsel", "Image")
        case "pdf": "PDF"
        case "video": "Video"
        case "audio": localized("Ses", "Audio")
        case "archive": localized("Arşiv", "Archive")
        case "text": localized("Metin", "Text")
        case "folder": localized("Klasör", "Folder")
        default: localized("Dosya", "File")
        }
    }

    // MARK: Clipboard

    private var dashboardClipboardSection: some View {
        let entries = clipboardHistoryManager.entries
        let selected = entries.first { $0.id == selectedClipboardID } ?? entries.first
        let linkCount = entries.filter { $0.linkURL != nil }.count
        let filtered = entries.filter { entry in
            switch clipboardFilter {
            case .all: true
            case .text: entry.linkURL == nil
            case .links: entry.linkURL != nil
            }
        }

        return HStack(spacing: 14) {
            dashboardCard {
                if let selected {
                    selectedClipboardCard(selected)
                } else {
                    emptyState("list.clipboard", localized("Kopyaladığın metinler burada görünür.", "Copied text appears here."))
                }
            }
            .frame(width: 230)

            dashboardCard(padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    if autoClearPicker == .clipboard {
                        autoClearChooser($settings.clipboardAutoClear)
                    } else {
                        HStack(spacing: 6) {
                            filterChip(localized("Tümü · \(entries.count)", "All · \(entries.count)"), isSelected: clipboardFilter == .all) { clipboardFilter = .all }
                            filterChip(localized("Metin · \(entries.count - linkCount)", "Text · \(entries.count - linkCount)"), isSelected: clipboardFilter == .text) { clipboardFilter = .text }
                            filterChip(localized("Bağlantı · \(linkCount)", "Links · \(linkCount)"), isSelected: clipboardFilter == .links) { clipboardFilter = .links }
                            Spacer(minLength: 0)
                            autoClearButton(.clipboard, settings.clipboardAutoClear)
                            roundIconButton("trash", label: localized("Geçmişi temizle", "Clear history"), size: 24) {
                                withAnimation(.easeInOut(duration: 0.2)) { clipboardHistoryManager.clear() }
                            }
                            .disabled(entries.isEmpty)
                            .opacity(entries.isEmpty ? 0.35 : 1)
                        }
                    }

                    if filtered.isEmpty {
                        emptyState("list.clipboard", localized("Burada henüz bir şey yok.", "Nothing here yet."))
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(
                                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                                spacing: 8
                            ) {
                                ForEach(filtered) { entry in
                                    clipboardTile(entry, isSelected: entry.id == selected?.id)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func selectedClipboardCard(_ entry: ClipboardEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                sectionLabel(localized("Seçili öğe", "Selected item"))
                Spacer()
                if let url = entry.linkURL {
                    roundIconButton("arrow.up.right", label: localized("Bağlantıyı aç", "Open link"), filled: true, size: 30) {
                        NSWorkspace.shared.open(url)
                    }
                }
                roundIconButton(clipboardHistoryManager.justCopied == entry.id ? "checkmark" : "doc.on.doc.fill", label: localized("Kopyala", "Copy"), filled: entry.linkURL == nil, size: 30) {
                    clipboardHistoryManager.copy(entry)
                }
            }
            Text(entry.preview)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(primaryColor)
                .lineLimit(4)
            Spacer(minLength: 0)
            Text(clipboardKind(entry) + " · " + entry.source)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(primaryColor.opacity(0.45))
                .lineLimit(1)
        }
    }

    private func clipboardTile(_ entry: ClipboardEntry, isSelected: Bool) -> some View {
        let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return Button {
            selectedClipboardID = entry.id
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: entry.linkURL == nil ? "text.alignleft" : "link")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(primaryColor.opacity(0.08)))
                    Spacer(minLength: 0)
                    Text(clipboardKind(entry) + " · " + entry.source)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(primaryColor.opacity(0.4))
                        .lineLimit(1)
                }
                Text(entry.preview)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(primaryColor.opacity(0.85))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(9)
            .frame(height: 74, alignment: .topLeading)
            .background(tileShape.fill(primaryColor.opacity(isSelected ? 0.1 : 0.06)))
            .overlay(tileShape.strokeBorder(isSelected ? accent : Color.clear, lineWidth: 1.5))
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(localized("Kopyala", "Copy")) { clipboardHistoryManager.copy(entry) }
            if let url = entry.linkURL {
                Button(localized("Bağlantıyı Aç", "Open Link")) { NSWorkspace.shared.open(url) }
            }
            Divider()
            Button(localized("Geçmişten Kaldır", "Remove from History")) {
                clipboardHistoryManager.remove(entry)
            }
        }
    }

    private func clipboardKind(_ entry: ClipboardEntry) -> String {
        entry.linkURL == nil ? localized("Metin", "Text") : localized("Bağlantı", "Link")
    }

    // MARK: Notifications

    private var dashboardNotificationsSection: some View {
        let items = notificationMonitor.items
        var appNames: [String] = []
        for item in items where !appNames.contains(item.appName) && appNames.count < 3 {
            appNames.append(item.appName)
        }
        // A filter whose app has dropped out of the chips would hide new
        // notifications with nothing on screen to say so; it lapses instead.
        let activeFilter = notificationFilter.flatMap { appNames.contains($0) ? $0 : nil }
        let filtered = activeFilter.map { name in items.filter { $0.appName == name } } ?? items

        return HStack(spacing: 14) {
            dashboardCard {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        sectionLabel(localized("Son bildirimler", "Recent notifications"))
                        Spacer()
                        roundIconButton("xmark", label: localized("Bildirimleri temizle", "Clear notifications")) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                notificationMonitor.clear()
                                notificationFilter = nil
                            }
                        }
                        .disabled(items.isEmpty)
                        .opacity(items.isEmpty ? 0.35 : 1)
                    }
                    Spacer(minLength: 0)
                    Text("\(items.count)")
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .foregroundStyle(primaryColor)
                    Text(
                        settings.isAccessibilityTrusted
                            ? localized("bu oturumda gelen bildirim", "notifications this session")
                            : localized("Ayarlar › İzinler'den Erişilebilirlik iznini ver.", "Allow Accessibility in Settings › Permissions.")
                    )
                    .font(.system(size: 10))
                    .foregroundStyle(primaryColor.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(width: 180)

            dashboardCard(padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    if autoClearPicker == .notifications {
                        autoClearChooser($settings.notificationAutoClear)
                    } else {
                        HStack(spacing: 6) {
                            filterChip(localized("Tümü", "All"), isSelected: activeFilter == nil) { notificationFilter = nil }
                            ForEach(appNames, id: \.self) { name in
                                filterChip(name, isSelected: activeFilter == name) { notificationFilter = name }
                            }
                            Spacer(minLength: 0)
                            autoClearButton(.notifications, settings.notificationAutoClear)
                        }
                    }

                    if filtered.isEmpty {
                        emptyState("bell", localized("Yeni bildirimler burada toplanır.", "New notifications collect here."))
                    } else {
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            ScrollView(.vertical, showsIndicators: true) {
                                LazyVStack(spacing: 7) {
                                    ForEach(filtered) { item in
                                        notificationRow(item)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func notificationRow(_ item: CapturedNotification) -> some View {
        let rowShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return Button {
            // Out of the way of what is about to open.
            closeOpenNotch()
            notificationMonitor.open(item)
        } label: {
            HStack(spacing: 10) {
                notificationAppIcon(item)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.appName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(primaryColor)
                            .lineLimit(1)
                        Text(relativeTime(item.date))
                            .font(.system(size: 9))
                            .foregroundStyle(primaryColor.opacity(0.4))
                    }
                    Text(item.headline)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(primaryColor.opacity(0.85))
                        .lineLimit(1)
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.system(size: 9.5))
                            .foregroundStyle(primaryColor.opacity(0.5))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(rowShape.fill(primaryColor.opacity(0.06)))
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(localized("Kaldır", "Remove")) { notificationMonitor.remove(item) }
        }
    }

    @ViewBuilder
    private func notificationAppIcon(_ item: CapturedNotification) -> some View {
        if let bundleIdentifier = item.bundleIdentifier,
           let icon = ViewCache.appIcon(bundleIdentifier: bundleIdentifier) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "bell.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Circle().fill(accent.opacity(0.15)))
        }
    }

    private func relativeTime(_ date: Date) -> String {
        guard Date().timeIntervalSince(date) > 50 else { return localized("şimdi", "now") }
        return ViewCache.relativeFormatter(turkish: settings.language == .turkish)
            .localizedString(for: date, relativeTo: .now)
    }

    /// Opens the notch straight onto the notifications list.
    private func openNotifications() {
        hoverTask?.cancel()
        isPinned = true
        selectDashboardSection(.notifications)
        setPresentation(.expanded)
    }

    /// Black with the theme colour washed in at the chosen tone. The band
    /// beside the camera housing stays pure black so the real notch blends in.
    private var dashboardSceneBackground: some View {
        ZStack {
            Color.black
            LinearGradient(
                colors: [
                    accent.opacity(settings.surfaceTone.tintOpacity),
                    accent.opacity(settings.surfaceTone.tintOpacity * 0.35),
                    .black
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .clear, location: 0.12),
                        .init(color: .black, location: 0.38)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            LinearGradient(colors: [.clear, .black.opacity(0.4)], startPoint: .top, endPoint: .bottom)
        }
        .animation(.easeInOut(duration: 0.25), value: settings.accentTheme)
        .animation(.easeInOut(duration: 0.25), value: settings.surfaceTone)
    }

    private var dashboardNavigationRow: some View {
        Group {
            if layout.hasCameraHousing {
                HStack(spacing: 0) {
                    dashboardNavigationLeading
                        .padding(.trailing, 6)
                        .frame(
                            width: dashboardNotchWingWidth,
                            alignment: .trailing
                        )

                    Color.clear
                        .frame(width: layout.cameraHousingWidth)
                        .accessibilityHidden(true)

                    dashboardNavigationTrailing
                        .padding(.leading, 6)
                        .frame(
                            width: dashboardNotchWingWidth,
                            alignment: .leading
                        )
                }
            } else {
                HStack(spacing: 8) {
                    dashboardNavigationLeading
                    Spacer(minLength: 12)
                    dashboardNavigationTrailing
                }
                .padding(.horizontal, bodyPadding(16, gap: 12))
            }
        }
        .frame(height: navigationBandHeight + navigationReachBelow)
        .padding(.bottom, 8 - navigationReachBelow)
        // The button names hang over the cards below.
        .zIndex(1)
    }

    private var navigationBandHeight: CGFloat {
        layout.hasCameraHousing ? max(layout.notchBandHeight + 8, 38) : 43
    }

    /// How far a top button answers below its row.
    private var navigationReachBelow: CGFloat { 6 }

    /// Beside the camera housing every tab gets the same slot, so none moves
    /// when another one is selected.
    private var navigationSlotWidth: CGFloat {
        guard layout.hasCameraHousing else { return 38 }
        // Never into the rounded corner.
        let available = dashboardNotchWingWidth - bodyInset - 8 - 6
        return min(38, available / CGFloat(max(visibleDashboardSections.count, 1)))
    }

    private var dashboardNavigationLeading: some View {
        HStack(spacing: 0) {
            ForEach(visibleDashboardSections, id: \.self) { section in
                dashboardNavigationItem(section)
            }
        }
    }

    /// The whole slot is the button, from the screen's top edge to just above
    /// the cards: the pointer can be thrown at it, no aiming needed.
    private func navigationButton<Content: View>(
        _ name: String,
        width: CGFloat,
        showsName: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(minWidth: width)
                .frame(height: navigationBandHeight)
                .padding(.bottom, navigationReachBelow)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isInside in
            withAnimation(.easeOut(duration: 0.12)) {
                if isInside {
                    hoveredNavigationItem = name
                } else if hoveredNavigationItem == name {
                    hoveredNavigationItem = nil
                }
            }
        }
        .overlay(alignment: .bottom) {
            if showsName, hoveredNavigationItem == name {
                Text(name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(primaryColor.opacity(0.95))
                    .padding(.horizontal, 9)
                    .frame(height: 21)
                    .background(Capsule().fill(Color(white: 0.2)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.45), radius: 5, y: 2)
                    .fixedSize()
                    .offset(y: 16)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .accessibilityLabel(Text(name))
    }

    private var visibleDashboardSections: [DashboardSection] {
        DashboardSection.allCases.filter { section in
            switch section {
            case .timer: settings.dashboardFocusTimerEnabled
            case .shelf: settings.dashboardFileShelfEnabled
            case .notifications: settings.dashboardNotificationsEnabled
            case .shortcuts: settings.shortcutsEnabled
            case .agents: settings.agentsEnabled
            case .clipboard: settings.dashboardClipboardEnabled
            case .calendar: settings.calendarEnabled
            case .home: true
            }
        }
    }

    private var dashboardNavigationTrailing: some View {
        HStack(spacing: 0) {
            navigationUtilityButton("gearshape.fill", localized("Ayarlar", "Settings")) {
                NotificationCenter.default.post(
                    name: .isloShowSettings,
                    object: nil
                )
            }

            navigationUtilityButton("chevron.up", localized("Küçült", "Collapse")) {
                isPinned = false
                setPresentation(.idle)
            }
        }
    }

    private func navigationUtilityButton(
        _ symbol: String,
        _ name: String,
        action: @escaping () -> Void
    ) -> some View {
        navigationButton(name, width: 40, action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(hoveredNavigationItem == name ? 1 : 0.78))
                .frame(width: 30, height: 30)
                .background(Circle().fill(primaryColor.opacity(hoveredNavigationItem == name ? 0.18 : 0.09)))
        }
    }

    private var dashboardNotchWingWidth: CGFloat {
        max((preferredSize.width - layout.cameraHousingWidth) / 2, 0)
    }

    /// One shared capsule slides to the selected tab. Without a camera
    /// housing there is room for the selected tab's name as well.
    private func dashboardNavigationItem(_ section: DashboardSection) -> some View {
        let name = dashboardSectionLabel(section)
        let isSelected = dashboardSection == section
        let isHovered = hoveredNavigationItem == name
        let showsLabel = isSelected && !layout.hasCameraHousing
        let badge = section == .notifications ? notificationMonitor.unreadCount : (section == .agents ? agentHub.waitingCount : 0)

        return navigationButton(name, width: navigationSlotWidth, showsName: !showsLabel) {
            selectDashboardSection(section)
        } content: {
            HStack(spacing: 6) {
                Image(systemName: dashboardSectionSymbol(section))
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 20)
                    .overlay(alignment: .topTrailing) { navigationBadge(badge) }

                if showsLabel {
                    Text(name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading)))
                }
            }
            .foregroundStyle(primaryColor.opacity(isSelected ? 1 : (isHovered ? 0.9 : 0.55)))
            .padding(.horizontal, showsLabel ? 11 : 0)
            .frame(minWidth: navigationSlotWidth - 2, minHeight: 30)
            .background {
                if isSelected {
                    Capsule()
                        .fill(primaryColor.opacity(0.17))
                        .matchedGeometryEffect(id: "selectedSection", in: navigationNamespace)
                } else if isHovered {
                    Capsule().fill(primaryColor.opacity(0.08))
                }
            }
        }
        .accessibilityValue(Text(badge > 0 ? "\(badge)" : ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func navigationBadge(_ count: Int) -> some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 8, weight: .heavy).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 3.5)
                .frame(minWidth: 13, minHeight: 13)
                .background(Capsule().fill(accent))
                .fixedSize()
                .offset(x: 5, y: -5)
        }
    }

    private func dashboardSectionSymbol(_ section: DashboardSection) -> String {
        switch section {
        case .home: "house.fill"
        case .agents: "terminal.fill"
        case .calendar: "calendar"
        case .timer: "timer"
        case .shelf: "tray.full.fill"
        case .clipboard: "list.clipboard.fill"
        case .notifications: "bell.fill"
        case .shortcuts: "bolt.fill"
        }
    }

    private func selectDashboardSection(_ section: DashboardSection) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            dashboardSection = section
        }
    }

    /// Rows spread over the card's full height, so nothing pools at the top.
    /// Displays without a notch get a shorter dashboard, so a compact
    /// version takes over when the full one doesn't fit.
    private var dashboardMediaPane: some View {
        ViewThatFits(in: .vertical) {
            mediaPane(compact: false)
            mediaPane(compact: true)
        }
    }

    private func mediaPane(compact: Bool) -> some View {
        let artworkSize: CGFloat = compact ? 52 : 68
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: compact ? 12 : 14) {
                sourceArtwork(size: artworkSize, cornerRadius: compact ? 12 : 15)
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)

                VStack(alignment: .leading, spacing: compact ? 2 : 3) {
                    playbackStatusLabel

                    Text(trackTitle)
                        .font(.system(size: compact ? 15 : 17, weight: .semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)

                    Text(artistTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryColor.opacity(0.58))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack {
                    HStack(spacing: 6) {
                        if settings.lyricsEnabled { lyricsToggle }
                        sourceBadge
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: artworkSize)

            Spacer(minLength: 4)

            if settings.lyricsEnabled && showsLyrics {
                lyricsSection
            } else {
                progressSection
            }

            Spacer(minLength: 4)

            if showsOutputPicker {
                outputPicker
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            } else {
                HStack(spacing: 8) {
                    playbackControls(compact: compact)
                    Spacer(minLength: 4)
                    outputButton
                    volumeSection
                        .frame(width: 122)
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Shows the current output's icon; opens the device chips.
    private var outputButton: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { showsOutputPicker = true }
        } label: {
            Image(systemName: audioDevices.currentOutput?.symbolName ?? "speaker.wave.2.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.78))
                .frame(width: 28, height: 28)
                .background(Circle().fill(primaryColor.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(localized("Ses çıkışı: ", "Output: ") + (audioDevices.currentOutput?.name ?? "—"))
        .accessibilityLabel(Text(localized("Ses çıkışını değiştir", "Change audio output")))
    }

    /// Every output as a chip; one click switches and closes the row.
    private var outputPicker: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(audioDevices.outputs) { device in
                        let isCurrent = device.id == audioDevices.currentOutputID
                        Button {
                            audioDevices.select(device)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { showsOutputPicker = false }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: device.symbolName)
                                    .font(.system(size: 10, weight: .semibold))
                                Text(device.name)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                                    .frame(maxWidth: 130)
                                if isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                }
                            }
                            .foregroundStyle(isCurrent ? accent : primaryColor.opacity(0.82))
                            .padding(.horizontal, 11)
                            .frame(height: 30)
                            .background(Capsule().fill(isCurrent ? accent.opacity(0.16) : primaryColor.opacity(0.07)))
                            .overlay(Capsule().strokeBorder(isCurrent ? accent.opacity(0.55) : Color.clear, lineWidth: 1))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            roundIconButton("xmark", label: localized("Kapat", "Close"), size: 28) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { showsOutputPicker = false }
            }
        }
        .frame(height: 34)
    }

    private var lyricsToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showsLyrics.toggle() }
            if showsLyrics { loadLyrics() }
        } label: {
            Image(systemName: "quote.bubble.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(showsLyrics ? Color.white : primaryColor.opacity(0.72))
                .frame(width: 30, height: 22)
                .background(Capsule().fill(showsLyrics ? accent : primaryColor.opacity(0.09)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(showsLyrics ? localized("İlerleme çubuğunu göster", "Show progress") : localized("Şarkı sözlerini göster", "Show lyrics"))
        .accessibilityLabel(Text(localized("Şarkı sözleri", "Lyrics")))
    }

    /// The line being sung, big, and the next one, dim; it slides up as the
    /// song moves on.
    private var lyricsSection: some View {
        TimelineView(.animation(minimumInterval: 0.2, paused: !mediaManager.isPlaying)) { context in
            let content = lyricsContent(at: mediaManager.estimatedPosition(at: context.date))
            VStack(alignment: .leading, spacing: 3) {
                Text(content.current)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .id("current-\(content.index)")
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)
                    ))
                Text(content.next)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(primaryColor.opacity(0.42))
                    .lineLimit(1)
                    .id("next-\(content.index)")
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 34, alignment: .leading)
            .clipped()
            .animation(.easeOut(duration: 0.28), value: content.index)
        }
        .onAppear(perform: loadLyrics)
        .accessibilityElement(children: .combine)
    }

    private func lyricsContent(at time: TimeInterval) -> (index: Int, current: String, next: String) {
        switch lyricsManager.state {
        case .synced(let lines):
            // A hair early, so the line appears as it's sung.
            if let index = LyricsManager.lineIndex(in: lines, at: time + 0.15) {
                return (index, lines[index].text, index + 1 < lines.count ? lines[index + 1].text : "")
            }
            return (-1, "♪", lines.first?.text ?? "")
        case .loading:
            return (-2, localized("Sözler yükleniyor…", "Loading lyrics…"), "")
        case .instrumental:
            return (-3, localized("♪ Enstrümantal", "♪ Instrumental"), "")
        case .plain(let lines):
            // Untimed lyrics move along with the song, roughly.
            let index = LyricsManager.estimatedIndex(lineCount: lines.count, at: time, duration: mediaManager.duration)
            return (index, lines[index], index + 1 < lines.count ? lines[index + 1] : "")
        case .notFound:
            return (-5, localized("Bu şarkının sözü bulunamadı", "No lyrics for this song"), "LRCLIB")
        case .offline:
            return (-7, localized("İnternet bağlantısı yok", "No internet connection"), localized("Bağlantı gelince sözler yüklenir", "Lyrics load once you're back online"))
        case .failed:
            return (-8, localized("Sözler şu an alınamıyor", "Lyrics can't be loaded right now"), localized("Sözler düğmesine yeniden basınca tekrar denenir", "Press the lyrics button again to retry"))
        case .unavailable:
            return (-4, localized("Sözlere şu an ulaşılamıyor", "Lyrics are unavailable right now"), localized("LRCLIB meşgul · birazdan yeniden denenecek", "LRCLIB is busy · trying again shortly"))
        case .idle:
            // With nothing playing, the title above already says so.
            return (-6, mediaManager.hasActiveTrack ? "♪" : "", "")
        }
    }

    private func loadLyrics() {
        guard settings.lyricsEnabled else { return }
        // Nothing playing: the last song's lines must not stay up.
        guard mediaManager.hasActiveTrack else {
            lyricsManager.reset()
            return
        }
        lyricsManager.load(
            title: mediaManager.trackName,
            artist: mediaManager.artistName,
            album: mediaManager.albumName,
            duration: mediaManager.duration
        )
    }

    @ViewBuilder
    private var playbackStatusLabel: some View {
        if mediaManager.hasActiveTrack {
            HStack(spacing: 5) {
                if mediaManager.isPlaying {
                    PlaybackWaveform(isPlaying: true, color: accent, scale: 0.55)
                } else {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 7, weight: .bold))
                }

                Text(
                    mediaManager.isPlaying
                        ? localized("ŞİMDİ ÇALIYOR", "NOW PLAYING")
                        : localized("DURAKLATILDI", "PAUSED")
                )
                .font(.system(size: 8.5, weight: .bold))
                .tracking(1.1)
            }
            .foregroundStyle(mediaManager.isPlaying ? accent : primaryColor.opacity(0.45))
            .accessibilityElement(children: .combine)
        }
    }

    /// A soft wash of the album art behind the media card.
    @ViewBuilder
    private var mediaArtworkGlow: some View {
        if let image = mediaManager.artwork {
            // Color.clear takes exactly the card's size; the filled artwork
            // overflows it and is clipped back to the card.
            Color.clear
                .overlay {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 36)
                        .saturation(1.35)
                        .opacity(0.4)
                }
                .clipShape(dashboardCardShape)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func dashboardSummaryCard(
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(accent.opacity(0.12)))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.system(size: 8))
                        .foregroundStyle(primaryColor.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(primaryColor.opacity(0.3))
            }
            .padding(.horizontal, 9)
            .frame(height: 39)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(primaryColor.opacity(0.075))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private var commandEchoHUD: some View {
        Group {
            if case .notification(let item) = displayedEcho {
                notificationHUD(item)
            } else if case .request(let item) = displayedEcho {
                requestHUD(item)
            } else if case .timerFinished = displayedEcho {
                systemEchoHUD
                    .contentShape(Rectangle())
                    .onTapGesture { openDashboard(at: .timer) }
            } else if case .upcomingEvent(let event) = displayedEcho {
                eventHUD(event)
            } else if case .headphones(let battery) = displayedEcho {
                headphoneHUD(battery)
            } else if case .screenshotPreview(let capture) = displayedEcho {
                screenshotHUD(capture)
            } else if case .downloadFinished(let download) = displayedEcho {
                downloadHUD(download)
            } else if case .rain(let outlook) = displayedEcho {
                rainHUD(outlook)
            } else if case .updateAvailable = displayedEcho {
                systemEchoHUD
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UpdateManager.shared.checkForUpdates()
                        dismissEcho()
                    }
            } else if case .agentFinished(let session) = displayedEcho {
                if session.note.isEmpty { agentHUD(session, isWaiting: false) } else { agentReportHUD(session) }
            } else if case .agentWaiting(let session) = displayedEcho {
                agentHUD(session, isWaiting: true)
            } else if case .agentPermission(let permission) = displayedEcho {
                agentPermissionHUD(permission)
            } else {
                systemEchoHUD
            }
        }
        // Meetings, rain, updates and the rest wait while the pointer is on
        // them, like the screenshot and download HUDs always did.
        .onHover(perform: echoHoverChanged)
    }

    /// Rain within the hour: when it starts, how likely, and the next two
    /// hours in quarter-hour bars. Clicking opens the hourly forecast.
    private func rainHUD(_ outlook: RainOutlook) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: outlook.isSnow ? "cloud.snow.fill" : "cloud.rain.fill")
                        .symbolRenderingMode(.multicolor)
                        .font(.system(size: 13))
                    Text(rainStartText(outlook))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)
                if layout.hasCameraHousing {
                    Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
                }
                Text(outlook.chance.map { localized("%\($0) olasılık", "\($0)% chance") } ?? rainAdvice(outlook))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 34)

            RainBars(slots: outlook.slots)
                .frame(height: 26)
                .padding(.horizontal, bodyPadding(18, gap: 16))
                .padding(.top, 8)
            HStack {
                Text(localized("Şimdi", "Now"))
                Spacer()
                Text(localized("+1 sa", "+1 h"))
                Spacer()
                Text(localized("+2 sa", "+2 h"))
            }
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.45))
            .padding(.horizontal, bodyPadding(18, gap: 16))
            .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture {
            showsForecast = true
            openForecastDay = weatherManager.snapshot?.upcomingDays.first?.date
            openDashboard(at: .home)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(rainStartText(outlook)))
    }

    private func rainStartText(_ outlook: RainOutlook) -> String {
        let minutes = Int((outlook.start.timeIntervalSinceNow / 60).rounded())
        guard minutes >= 5 else {
            return outlook.isSnow
                ? localized("Kar başlamak üzere", "Snow is about to start")
                : localized("Yağmur başlamak üzere", "Rain is about to start")
        }
        let rounded = max(5, (minutes + 2) / 5 * 5)
        return outlook.isSnow
            ? localized("\(rounded) dk sonra kar", "Snow in \(rounded) min")
            : localized("\(rounded) dk sonra yağmur", "Rain in \(rounded) min")
    }

    private func rainAdvice(_ outlook: RainOutlook) -> String {
        outlook.isSnow ? localized("Sıkı giyin", "Bundle up") : localized("Şemsiyeni al", "Take an umbrella")
    }

    /// A meeting is about to start: its title and time on the left, Join
    /// (for video calls) on the right. Clicking anywhere joins or opens it.
    private func eventHUD(_ event: CalendarEventInfo) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                RingingSymbol(symbol: "calendar", tint: Color(nsColor: event.color))
                    .id(displayedEchoRevision)
                VStack(alignment: .leading, spacing: 0) {
                    Text(event.title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(eventTimeText(event, now: Date()))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)

            if layout.hasCameraHousing {
                Color.clear
                    .frame(width: layout.cameraHousingWidth)
                    .accessibilityHidden(true)
            }

            HStack {
                Spacer(minLength: 0)
                if event.joinURL != nil {
                    Text(localized("Katıl", "Join"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.green))
                } else {
                    Text(dashboardTime(event.start))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 40)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture {
            commandEchoTask?.cancel()
            isCommandEchoVisible = false
            resizeSurface(to: preferredSize, animation: presentationAnimation)
            calendarManager.join(event)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// A new screenshot under the notch: drag the thumbnail anywhere, or
    /// copy, shelve, reveal or bin it.
    private func screenshotHUD(_ capture: ScreenshotCapture) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(accent)
                    Text(localized("Ekran görüntüsü", "Screenshot"))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)
                if layout.hasCameraHousing {
                    Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
                }
                // Other apps' keys reach islo. only with Accessibility.
                Text(settings.isAccessibilityTrusted
                     ? localized("⌘C ile kopyala", "⌘C to copy")
                     : localized("Sürükleyip bırakabilirsin", "Drag it anywhere"))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 34)

            HStack(alignment: .center, spacing: 12) {
                Group {
                    if let thumbnail = capture.thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Color.white.opacity(0.08)
                            Image(systemName: "photo").foregroundStyle(.white.opacity(0.5))
                        }
                    }
                }
                .frame(width: 124, height: 78)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                .contentShape(Rectangle())
                .onDrag { fileShelfManager.dragOut(capture.url) }
                .onTapGesture {
                    NSWorkspace.shared.open(capture.url)
                    dismissEcho()
                }
                .help(localized("Aç ya da sürükleyip bırak", "Open, or drag and drop"))

                VStack(alignment: .leading, spacing: 9) {
                    Text(capture.name)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        echoAction("doc.on.doc", localized("Kopyala", "Copy"), id: "copy") {
                            copyScreenshot(capture)
                        }
                        if settings.dashboardFileShelfEnabled {
                            echoAction("tray.and.arrow.down", localized("Rafa ekle", "Shelf"), id: "shelf") {
                                fileShelfManager.add(capture.url)
                            }
                        }
                        echoAction("folder", localized("Göster", "Show"), id: "show", closes: true) {
                            NSWorkspace.shared.activateFileViewerSelecting([capture.url])
                        }
                        echoAction("trash", localized("Sil", "Delete"), id: "trash", closes: true, destructive: true) {
                            NSWorkspace.shared.recycle([capture.url])
                        }
                    }
                }
            }
            .padding(.horizontal, bodyPadding(18, gap: 16))
            .padding(.top, 6)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover(perform: echoHoverChanged)
    }

    /// The image itself, for pasting into a chat or a document, and the
    /// file, for pasting into Finder.
    private func copyScreenshot(_ capture: ScreenshotCapture) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var objects: [NSPasteboardWriting] = [capture.url as NSURL]
        if let image = NSImage(contentsOf: capture.url) { objects.insert(image, at: 0) }
        pasteboard.writeObjects(objects)
    }

    /// The screenshot the preview shows right now, if it is up.
    private var shownScreenshot: ScreenshotCapture? {
        guard isCommandEchoVisible, case .screenshotPreview(let capture) = displayedEcho else { return nil }
        return capture
    }

    /// While the preview is up, ⌘C copies the screenshot: in other apps
    /// through a global monitor, in islo.'s own windows through a local one.
    private func setScreenshotCopyKey(enabled: Bool) {
        screenshotCopyMonitors.forEach(NSEvent.removeMonitor)
        screenshotCopyMonitors = []
        guard enabled else { return }
        func isCopy(_ event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function, .help])
            return modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "c"
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard isCopy(event) else { return }
            Task { @MainActor in copyShownScreenshotFromKey() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if isCopy(event) {
                Task { @MainActor in copyShownScreenshotFromKey() }
            }
            return event
        }
        screenshotCopyMonitors = [global, local].compactMap { $0 }
    }

    private func copyShownScreenshotFromKey() {
        guard let capture = shownScreenshot else { return }
        // The app in front copies its own selection on the same ⌘C; writing
        // a moment later makes the screenshot what ends up on the clipboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            copyScreenshot(capture)
            let written = NSPasteboard.general.changeCount
            withAnimation(.easeOut(duration: 0.15)) { echoActionDone = "copy" }
            scheduleEchoHide(after: 1.4)
            // A slow app can still write after that; write once more.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if NSPasteboard.general.changeCount != written { copyScreenshot(capture) }
            }
        }
    }

    /// A finished download: open it or show it in Finder.
    private func downloadHUD(_ download: FinishedDownload) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: download.isAirDrop ? "dot.radiowaves.left.and.right" : "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .id(displayedEchoRevision)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                VStack(alignment: .leading, spacing: 0) {
                    Text(commandEchoTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(download.name)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)

            if layout.hasCameraHousing {
                Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button {
                    downloadMonitor.open(download)
                    dismissEcho()
                } label: {
                    Text(localized("Aç", "Open"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.white))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    downloadMonitor.reveal(download)
                    dismissEcho()
                } label: {
                    Text(localized("Göster", "Show"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 11)
                        .frame(height: 22)
                        .background(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 40)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover(perform: echoHoverChanged)
    }

    /// A small HUD button; shows a checkmark for a moment after it runs.
    private func echoAction(
        _ symbol: String,
        _ title: String,
        id: String,
        closes: Bool = false,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            if closes {
                dismissEcho()
            } else {
                withAnimation(.easeOut(duration: 0.15)) { echoActionDone = id }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: echoActionDone == id ? "checkmark" : symbol)
                    .font(.system(size: 9.5, weight: .bold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(destructive ? Color(red: 1, green: 0.45, blue: 0.42) : .white)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(.white.opacity(echoActionDone == id ? 0.2 : 0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
    }

    /// Headphones just became the output: their name on the left, battery
    /// levels (left, right and case for AirPods) on the right.
    private func headphoneHUD(_ battery: HeadphoneBattery) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: battery.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .id(displayedEchoRevision)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                Text(battery.name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)

            if layout.hasCameraHousing {
                Color.clear
                    .frame(width: layout.cameraHousingWidth)
                    .accessibilityHidden(true)
            }

            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if battery.hasLevels {
                    if let left = battery.left { headphoneLevel(localized("Sol", "L"), left) }
                    if let right = battery.right { headphoneLevel(localized("Sağ", "R"), right) }
                    if let caseLevel = battery.caseLevel { headphoneLevel(localized("Kutu", "Case"), caseLevel) }
                    if let main = battery.main, battery.left == nil, battery.right == nil {
                        headphoneLevel(nil, main)
                    }
                } else {
                    Text(localized("Bağlandı", "Connected"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 40)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
    }

    private func headphoneLevel(_ label: String?, _ level: Int) -> some View {
        HStack(spacing: 3) {
            if let label {
                Text(label)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
            }
            Text(percentText(level))
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(level <= 20 ? Color.red : Color.white)
        }
    }

    private func privacyKindText(_ usage: PrivacyUsage) -> String {
        usage.camera ? localized("Kamera", "Camera") : localized("Mikrofon", "Microphone")
    }

    private func privacyDetailText(_ usage: PrivacyUsage) -> String {
        switch (usage.camera, usage.microphone) {
        case (true, true): localized("Kamera ve mikrofon açık", "Camera and microphone on")
        case (true, false): localized("Kamera açık", "Camera on")
        default: localized("Mikrofon açık", "Microphone on")
        }
    }

    private func percentText(_ value: Int) -> String {
        settings.language == .turkish ? "%\(value)" : "\(value)%"
    }

    private func openDashboard(at section: DashboardSection) {
        commandEchoTask?.cancel()
        isCommandEchoVisible = false
        dashboardSection = section
        isPinned = true
        setPresentation(.expanded)
    }

    /// The notch widens to show a new notification. Clicking it opens the
    /// notifications list.
    private func notificationHUD(_ item: CapturedNotification) -> some View {
        let showsContent = settings.notificationPreviewStyle == .content
        let unread = max(notificationMonitor.unreadCount, 1)
        let isVIP = settings.isVIP(item)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    if showsContent {
                        notificationAppIcon(item)
                            .frame(width: 16, height: 16)
                        Text(item.appName)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        if isVIP {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(vipGold)
                                .accessibilityLabel(Text("VIP"))
                        }
                    } else {
                        Image(systemName: "bell.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(accent)
                        Text(
                            localized(
                                "\(unread) yeni bildirim",
                                unread == 1 ? "1 new notification" : "\(unread) new notifications"
                            )
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    }
                }
                .frame(
                    maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity,
                    alignment: .leading
                )

                if layout.hasCameraHousing {
                    Color.clear
                        .frame(width: layout.cameraHousingWidth)
                        .accessibilityHidden(true)
                }

                Text(showsContent ? localized("şimdi", "now") : "")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(
                        maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity,
                        alignment: .trailing
                    )
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 34)

            if showsContent {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.headline)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isVIP ? vipGold : Color.white)
                        .lineLimit(1)
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, bodyPadding(18, gap: 16))
                .padding(.top, 4)
            }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                // The message itself when it is shown; the list for a count.
                guard showsContent else { return openNotifications() }
                notificationMonitor.markAllRead()
                dismissEcho()
                notificationMonitor.open(item)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(Text(showsContent ? localized("Bildirimi açar", "Opens the notification") : localized("Bildirimleri açar", "Opens notifications")))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var vipGold: Color { Color(red: 1, green: 0.8, blue: 0.32) }

    // MARK: Calls and AirDrop

    private var answerGreen: Color { Color(red: 0.19, green: 0.82, blue: 0.35) }
    private var declineRed: Color { Color(red: 1, green: 0.27, blue: 0.23) }

    private func requestTitle(_ item: CapturedNotification) -> String {
        switch item.requestKind {
        case .call where item.isWhatsAppCall:
            item.isOngoingCall ? localized("WhatsApp'ta", "On WhatsApp") : localized("WhatsApp araması", "WhatsApp call")
        case .call: item.isOngoingCall ? localized("Aramada", "On a call") : localized("Gelen arama", "Incoming call")
        case .airDrop: "AirDrop"
        case .other: item.appName
        }
    }

    /// A call or an AirDrop that waits for an answer. Ringing: who it is
    /// and the banner's own buttons. Answered: the caller, how long it has
    /// lasted and a way to hang up, all in the band beside the camera.
    @ViewBuilder
    private func requestHUD(_ item: CapturedNotification) -> some View {
        if item.isOngoingCall {
            ongoingCallHUD(item)
        } else {
            ringingRequestHUD(item)
        }
    }

    private func ringingRequestHUD(_ item: CapturedNotification) -> some View {
        let tint: Color = item.requestKind == .call ? answerGreen : accent
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: item.requestSymbolName)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(tint)
                    Text(requestTitle(item))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .leading)
                if layout.hasCameraHousing {
                    Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
                }
                Button {
                    notificationMonitor.releaseRequest()
                } label: {
                    Image(systemName: "rectangle.topthird.inset.filled")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(releaseLabel(item))
                .accessibilityLabel(Text(releaseLabel(item)))
                .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .frame(height: layout.hasCameraHousing ? layout.notchBandHeight : 40)

            HStack(spacing: 10) {
                // AirDrop's title only repeats its name; its message says
                // who is sending what.
                let repeatsName = item.title.isEmpty || item.title.lowercased() == item.appName.lowercased()
                VStack(alignment: .leading, spacing: 2) {
                    if item.isArrivingCall {
                        Text(localized("Arama geliyor…", "Call coming in…"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    } else if repeatsName {
                        Text(item.body)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(item.title)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        if !item.detail.isEmpty {
                            Text(item.detail)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 6)
                if item.isArrivingCall || notificationMonitor.pendingRole == .accept {
                    // Before macOS has the buttons ready, and while an
                    // answered call connects.
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.small)
                            .colorScheme(.dark)
                        if notificationMonitor.pendingRole == .accept {
                            Text(localized("Bağlanıyor…", "Connecting…"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        ForEach(requestButtons(item), id: \.self) { action in
                            requestButton(action, on: item)
                        }
                    }
                    .disabled(notificationMonitor.pendingRole != nil)
                    .opacity(notificationMonitor.pendingRole != nil ? 0.5 : 1)
                }
            }
            .padding(.horizontal, bodyPadding(18, gap: 16))
            .frame(maxHeight: .infinity)
            .padding(.bottom, 6)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover(perform: echoHoverChanged)
    }

    private func releaseLabel(_ item: CapturedNotification) -> String {
        item.isWhatsAppCall
            ? localized("WhatsApp'ın penceresinde göster", "Show in WhatsApp's window")
            : localized("macOS bildiriminde göster", "Show macOS's own banner")
    }

    /// Decline first, accept last (where the hand ends up); at most one
    /// extra button the banner offers.
    private func requestButtons(_ item: CapturedNotification) -> [NotificationAction] {
        let extras = item.actions.filter { $0.role == .other }.prefix(1)
        return [item.action(.decline)].compactMap { $0 } + extras + [item.action(.accept)].compactMap { $0 }
    }

    private func requestButton(_ action: NotificationAction, on item: CapturedNotification) -> some View {
        let fill: Color = switch action.role {
        case .accept: answerGreen
        case .decline, .end: declineRed
        case .mute, .other: Color.white.opacity(0.14)
        }
        return Button {
            notificationMonitor.perform(action, on: item)
        } label: {
            Text(action.title)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 13)
                .frame(height: 26)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func ongoingCallHUD(_ item: CapturedNotification) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "phone.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(answerGreen)
                Text(item.headline)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if isAgentLive, agentHub.waitingCount > 0 {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.orange)
                        .help(localized("Bir ajan seni bekliyor", "An agent is waiting for you"))
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, maxHeight: .infinity, alignment: .leading)
            // The way into the dashboard while the call has the notch.
            .contentShape(Rectangle())
            .onTapGesture { openDashboard(at: isAgentLive && agentHub.waitingCount > 0 ? .agents : .home) }
            if layout.hasCameraHousing {
                Color.clear.frame(width: layout.cameraHousingWidth).accessibilityHidden(true)
            }
            HStack(spacing: 7) {
                TimelineView(.periodic(from: item.date, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(item.date)))
                    Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(answerGreen)
                }
                if let mute = item.action(.mute) {
                    // The button says what it would do next: "unmute"
                    // means the microphone is off now.
                    let isMuted = ["sesi aç", "unmute", "sessizden çıkar"].contains(mute.title.lowercased())
                    callIconButton(
                        isMuted ? "mic.slash.fill" : "mic.fill",
                        fill: isMuted ? Color.white.opacity(0.9) : Color.white.opacity(0.16),
                        glyph: isMuted ? .black : .white,
                        label: mute.title
                    ) {
                        notificationMonitor.perform(mute, on: item)
                    }
                }
                if item.isWhatsAppCall {
                    // WhatsApp's window holds the rest (camera, adding
                    // someone); it comes back on request.
                    callIconButton("rectangle.topthird.inset.filled", fill: Color.white.opacity(0.16), label: releaseLabel(item)) {
                        notificationMonitor.releaseRequest()
                    }
                }
                if let end = item.action(.end) {
                    callIconButton("phone.down.fill", fill: declineRed, label: end.title) {
                        notificationMonitor.perform(end, on: item)
                    }
                } else {
                    // Buttons islo. doesn't know by name are offered as
                    // macOS words them.
                    ForEach(Array(item.actions.filter { $0.role != .mute }.prefix(2)), id: \.self) { action in
                        Button {
                            notificationMonitor.perform(action, on: item)
                        } label: {
                            Text(action.title)
                                .font(.system(size: 9.5, weight: .bold))
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .frame(height: 21)
                                .background(Capsule().fill(Color.white.opacity(0.16)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: layout.hasCameraHousing ? commandEchoWingWidth : .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover(perform: echoHoverChanged)
    }

    private func callIconButton(
        _ symbol: String,
        fill: Color,
        glyph: Color = .white,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(glyph)
                .frame(width: 30, height: 21)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(Text(label))
    }

    private var systemEchoHUD: some View {
        Group {
            if layout.hasCameraHousing {
                HStack(spacing: 0) {
                    commandEchoLeading
                        .frame(width: commandEchoWingWidth, alignment: .leading)
                    Color.clear
                        .frame(width: layout.cameraHousingWidth)
                        .accessibilityHidden(true)
                    commandEchoTrailing
                        .frame(width: commandEchoWingWidth, alignment: .trailing)
                }
                .padding(.horizontal, 18)
                .padding(.top, 2)
            } else {
                HStack(spacing: 12) {
                    commandEchoLeading
                    if let value = commandEchoValue, !isPowerEcho {
                        // No camera housing in the middle: show the level.
                        echoLevelBar(value)
                    } else {
                        Spacer(minLength: 8)
                    }
                    commandEchoTrailing
                }
                .padding(.horizontal, bodyPadding(18, gap: 12))
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text([commandEchoTitle, commandEchoDetail].filter { !$0.isEmpty }.joined(separator: ", ")))
    }

    /// A dashed drop zone under the camera housing with one target for the
    /// shelf and one for AirDrop.
    private var fileDropHUD: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                localized("Dosyaları buraya bırak", "Drop your files here"),
                systemImage: "tray.and.arrow.down.fill"
            )
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.62))
            .padding(.leading, 1)

            HStack(spacing: 9) {
                fileDropTile(
                    .shelf,
                    symbol: "tray.and.arrow.down.fill",
                    title: localized("Raf", "Shelf"),
                    isTargeted: $isShelfTileTargeted
                )
                fileDropTile(
                    .airDrop,
                    symbol: "dot.radiowaves.right",
                    title: "AirDrop",
                    isTargeted: $isAirDropTileTargeted
                )
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(0.22),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                )
        }
        .padding(.horizontal, bodyPadding(9, gap: 3))
        .padding(.top, layout.hasCameraHousing ? layout.notchBandHeight : 9)
        .padding(.bottom, 9)
    }

    private func fileDropTile(
        _ target: FileDropTarget,
        symbol: String,
        title: String,
        isTargeted: Binding<Bool>
    ) -> some View {
        // Hovering the zone outside both tiles drops onto the shelf, so the
        // shelf lights up for it as well.
        let isHighlighted = isTargeted.wrappedValue ||
            (target == .shelf && isFileDropTargeted)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(isHighlighted ? 1 : 0.82))
        .frame(maxWidth: .infinity)
        .frame(height: 47)
        .background(shape.fill(Color.white.opacity(isHighlighted ? 0.17 : 0.07)))
        .overlay {
            shape.strokeBorder(
                Color.white.opacity(isHighlighted ? 0.55 : 0.18),
                style: StrokeStyle(lineWidth: 1, dash: isHighlighted ? [] : [4, 4])
            )
        }
        .scaleEffect(isHighlighted ? 1.03 : 1)
        .animation(.easeOut(duration: 0.15), value: isHighlighted)
        .contentShape(shape)
        .onDrop(
            of: [UTType.fileURL.identifier],
            isTargeted: isTargeted
        ) { providers in
            handleFileDrop(providers, to: target)
        }
    }

    private func echoLevelBar(_ value: Double) -> some View {
        Capsule()
            .fill(Color.white.opacity(0.16))
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(geometry.size.width * min(max(value, 0), 1), 5))
                }
            }
            .frame(height: 5)
            .animation(.spring(response: 0.22, dampingFraction: 0.9), value: value)
            .accessibilityHidden(true)
    }

    private var commandEchoLeading: some View {
        HStack(spacing: 9) {
            if case .timerFinished = displayedEcho {
                RingingSymbol(symbol: displayedEcho.symbolName, tint: accent)
                    .id(displayedEchoRevision)
            } else if case .privacy(let usage) = displayedEcho {
                PrivacyDots(usage: usage, size: 9)
            } else if case .power(let event) = displayedEcho {
                switch event {
                case .pluggedIn(let level, let charging):
                    BatteryGlyph(level: level, isCharging: charging).id(displayedEchoRevision)
                case .unplugged(let level), .low(let level):
                    BatteryGlyph(level: level, isCharging: false).id(displayedEchoRevision)
                }
            } else {
                Image(systemName: displayedEcho.symbolName)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .id(displayedEchoRevision)
                    .transition(.opacity.combined(with: .scale(scale: 0.72)))
            }

            if commandEchoValue == nil || isPowerEcho {
                Text(commandEchoTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
        }
    }

    private var commandEchoTrailing: some View {
        Group {
            if let value = commandEchoValue {
                AnimatedPercentText(value: value, isTurkish: settings.language == .turkish)
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
                    .animation(.spring(response: 0.22, dampingFraction: 0.9), value: value)
            } else {
                Text(commandEchoDetail)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            }
        }
    }

    private var isPowerEcho: Bool {
        if case .power = displayedEcho { return true }
        return false
    }

    private var commandEchoValue: Double? {
        switch displayedEcho {
        case .volume(let value), .brightness(let value): value
        case .power(let event):
            switch event {
            case .pluggedIn(let level, _), .unplugged(let level), .low(let level): Double(level) / 100
            }
        case .copied, .pasted, .screenshot, .capsLock, .mediaSkip, .trackChanged, .notification, .request,
             .timerFinished, .upcomingEvent, .headphones, .privacy, .screenshotPreview, .downloadFinished, .rain,
             .agentFinished, .agentWaiting, .agentPermission, .updateAvailable: nil
        }
    }

    private var commandEchoTitle: String {
        switch displayedEcho {
        case .volume: localized("Ses", "Volume")
        case .brightness: localized("Parlaklık", "Brightness")
        case .copied: localized("Kopyalandı", "Copied")
        case .pasted: localized("Yapıştırıldı", "Pasted")
        case .screenshot: localized("Ekran görüntüsü alındı", "Screenshot captured")
        case .capsLock(let enabled): enabled ? "Caps Lock" : localized("Caps Lock kapalı", "Caps Lock off")
        case .mediaSkip(let direction): direction == .next
            ? localized("Sonraki parça", "Next track")
            : localized("Önceki parça", "Previous track")
        case .trackChanged(let title, _): title
        case .notification(let item): item.appName
        case .request(let item): requestTitle(item)
        case .rain(let outlook): rainStartText(outlook)
        case .agentFinished(let session): localized("\(session.source.name) bitirdi", "\(session.source.name) finished")
        case .agentWaiting(let session): localized("\(session.source.name) seni bekliyor", "\(session.source.name) is waiting for you")
        case .agentPermission(let permission): agentRequestKind(permission)
        case .updateAvailable(let version): localized("islo. \(version) hazır", "islo. \(version) is ready")
        case .upcomingEvent(let event): event.title
        case .headphones(let battery): battery.name
        case .privacy(let usage): usage.appName ?? privacyKindText(usage)
        case .screenshotPreview: localized("Ekran görüntüsü", "Screenshot")
        case .downloadFinished(let download): download.isAirDrop ? localized("AirDrop ile alındı", "Received via AirDrop") : localized("İndirildi", "Downloaded")
        case .power(let event):
            switch event {
            case .pluggedIn(_, let charging): charging ? localized("Şarj oluyor", "Charging") : localized("Güç bağlandı", "Power connected")
            case .unplugged: localized("Pil gücünde", "On battery")
            case .low: localized("Pil zayıf", "Battery low")
            }
        case .timerFinished(let finish):
            switch finish {
            case .timer: localized("Süre doldu", "Time's up")
            case .focusDone: localized("Mola zamanı", "Time for a break")
            case .breakDone: localized("Odak zamanı", "Back to focus")
            }
        }
    }

    private var commandEchoDetail: String {
        switch displayedEcho {
        case .screenshot(let filename): filename
        case .copied: localized("Panoya eklendi", "Added to clipboard")
        case .pasted: localized("Panodan yapıştırıldı", "Pasted from clipboard")
        case .capsLock(let enabled): enabled ? localized("Açık", "On") : localized("Kapalı", "Off")
        case .mediaSkip: localized("Parça değiştiriliyor", "Changing track")
        case .trackChanged: artistTitle
        case .notification(let item), .request(let item): item.headline
        case .rain(let outlook): rainAdvice(outlook)
        case .agentFinished(let session), .agentWaiting(let session): session.project
        case .agentPermission(let permission): permission.project
        case .updateAvailable: localized("Güncellemek için tıkla", "Click to update")
        case .upcomingEvent(let event): eventTimeText(event, now: Date())
        case .headphones: localized("Bağlandı", "Connected")
        case .privacy(let usage): privacyDetailText(usage)
        case .screenshotPreview(let capture): capture.name
        case .downloadFinished(let download): download.name
        case .power: ""
        case .timerFinished(let finish):
            switch finish {
            case .timer: localized("Zamanlayıcı bitti", "Timer finished")
            case .focusDone: localized("\(focusTimerManager.breakMinutes) dk mola", "\(focusTimerManager.breakMinutes) min break")
            case .breakDone: localized("\(focusTimerManager.focusMinutes) dk odak", "\(focusTimerManager.focusMinutes) min focus")
            }
        case .volume, .brightness: ""
        }
    }

    private var commandEchoWingWidth: CGFloat {
        max((commandEchoPreferredSize.width - layout.cameraHousingWidth) / 2 - 18, 56)
    }

    private func showCommandEchoIfNeeded() {
        showEcho(commandEchoManager.event)
    }

    /// Alerts worth seeing later when they arrive while the dashboard is open
    /// (a screenshot, a download, headphones…). Volume and the like aren't;
    /// notifications collect in their tab and requests take the notch anyway.
    private func holdsForLater(_ kind: CommandEchoKind) -> Bool {
        switch kind {
        case .screenshotPreview, .downloadFinished, .headphones, .power, .timerFinished,
             .rain, .privacy, .agentFinished, .agentWaiting, .updateAvailable: true
        default: false
        }
    }

    private func showEcho(_ incoming: CommandEchoKind) {
        // The open dashboard already shows volume and playback; swapping it
        // for a HUD would yank it away mid-interaction.
        let isAllowed: Bool
        switch incoming {
        case .notification, .request: isAllowed = settings.dashboardNotificationsEnabled
        // The user set this countdown; always say when it ends.
        case .timerFinished: isAllowed = true
        case .upcomingEvent: isAllowed = settings.calendarEnabled && settings.calendarAlertsEnabled
        case .power, .headphones: isAllowed = settings.devicesHUDEnabled
        case .privacy: isAllowed = settings.privacyIndicatorEnabled
        case .screenshotPreview: isAllowed = settings.screenshotPreviewEnabled
        case .downloadFinished: isAllowed = settings.downloadsEnabled
        case .rain: isAllowed = settings.weatherEnabled && settings.rainAlertsEnabled
        case .agentFinished, .agentWaiting, .agentPermission: isAllowed = settings.agentsEnabled
        case .updateAvailable: isAllowed = true
        // The preview replaces the plain "Screenshot captured" echo.
        case .screenshot: isAllowed = settings.dashboardCommandEchoEnabled && !settings.screenshotPreviewEnabled
        // Its own switch; not tied to the volume/brightness HUD.
        case .trackChanged: isAllowed = settings.showOnTrackChange
        // The keys work without a player too; there is no next track then.
        case .mediaSkip: isAllowed = settings.dashboardCommandEchoEnabled && mediaManager.hasActiveTrack
        default: isAllowed = settings.dashboardCommandEchoEnabled
        }
        guard isAllowed else { return }
        // During a call its microphone (or camera) is the call itself, and
        // the call's own HUD is up: "microphone on" would only cover it.
        if case .privacy = incoming, notificationMonitor.liveRequest?.requestKind == .call { return }
        guard presentation == .idle else {
            if holdsForLater(incoming) { heldEcho = (incoming, Date()) }
            return
        }
        // Volume, copy and the like never cover a notification, a meeting,
        // a finished timer or a device/privacy alert that is showing.
        // (A call that was just answered is the same HUD moving on.)
        var continuesRequest = false
        if case .request = displayedEcho, case .request = incoming { continuesRequest = true }
        // A call or an AirDrop, ringing or under way, takes the notch from
        // any other HUD.
        var isRequest = false
        if case .request = incoming { isRequest = true }
        if isCommandEchoVisible, displayedEcho.isImportant, !incoming.isImportant, !continuesRequest, !isRequest { return }
        // A ringing call or an AirDrop waiting for an answer keeps the notch:
        // macOS's own banner is held back meanwhile, so covering it would
        // leave nowhere to answer. Notifications still collect in their tab.
        if isCommandEchoVisible, case .request = displayedEcho, displayedEcho.isImportant, !continuesRequest { return }
        // One request at a time: the next one waits its turn (it is offered
        // when the notch is free) instead of swapping in under the pointer.
        if isCommandEchoVisible, case .agentPermission(let new) = incoming, case .agentPermission(let shown) = displayedEcho,
           new.id != shown.id, agentHub.pending.contains(where: { $0.id == shown.id }) { return }
        // Nor does it cover a call under way, whose buttons are in the
        // notch; the call shows that an agent waits.
        if isCommandEchoVisible, case .agentPermission = incoming, case .request = displayedEcho { return }
        commandEchoTask?.cancel()
        // A HUD swapped out under the pointer never reports the hover
        // ending; the new one starts clean so it can dismiss itself.
        isEchoHovered = false
        displayedEcho = incoming
        displayedEchoRevision &+= 1
        echoShownAt = Date()
        echoActionDone = nil
        let echoAnimation: Animation = reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.3, dampingFraction: 0.86)
        withAnimation(echoAnimation) {
            isCommandEchoVisible = true
        }
        resizeSurface(to: preferredSize, animation: echoAnimation)
        let duration: Double
        switch incoming {
        case .notification(let item):
            // Messages from VIPs stay longer.
            duration = settings.isVIP(item) ? 9 : 4.5
        case .headphones: duration = 4.5
        case .timerFinished: duration = 5
        case .upcomingEvent: duration = 10
        case .power: duration = 3
        case .privacy: duration = 3.5
        case .screenshotPreview: duration = 7
        case .downloadFinished: duration = 6
        case .rain: duration = 7
        // Long enough to read what it did.
        case .agentFinished(let session): duration = session.note.isEmpty ? 6 : 10
        case .updateAvailable: duration = 9
        case .agentWaiting: duration = 9
        // Stays while the agent waits; a click or the terminal ends it.
        case .agentPermission: duration = 3_600
        // Stays for as long as it rings, or the call lasts.
        case .request: duration = 3_600
        case .screenshot: duration = 3.2
        case .trackChanged: duration = settings.trackChangeDisplayDuration
        default: duration = 1.45
        }
        echoDeadline = Date().addingTimeInterval(duration)
        scheduleEchoHide(after: duration, animation: echoAnimation)
    }

    /// What is left of the HUD's own time, at least the short grace after
    /// the pointer leaves: passing over a 7-second preview mustn't cut it.
    private var echoTimeLeft: Double {
        max(echoDeadline.timeIntervalSinceNow, 1.6)
    }

    /// Hides the HUD after `delay`, unless the pointer is on it; leaving it
    /// starts a short countdown again.
    private func scheduleEchoHide(after delay: Double, animation: Animation? = nil) {
        commandEchoTask?.cancel()
        let echoAnimation: Animation = animation ?? (reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.3, dampingFraction: 0.86))
        commandEchoTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if isEchoHovered {
                    // The hover exit can be missed (the HUD changed or
                    // resized under the pointer); trust the real pointer.
                    if isPointer(insideFrameOf: preferredSize) {
                        scheduleEchoHide(after: 1, animation: echoAnimation)
                    } else {
                        isEchoHovered = false
                        scheduleEchoHide(after: echoTimeLeft, animation: echoAnimation)
                    }
                    return
                }
                withAnimation(echoAnimation) {
                    isCommandEchoVisible = false
                }
                resizeSurface(to: preferredSize, animation: echoAnimation)
            }
        }
    }

    private func echoHoverChanged(_ hovering: Bool) {
        isEchoHovered = hovering
        // A call, an AirDrop or an agent's request stays until it is
        // answered; the pointer passing over it must not start its exit.
        switch displayedEcho {
        case .request, .agentPermission: return
        default: break
        }
        if hovering {
            // Not cancelled outright: the check keeps the HUD up while the
            // pointer is really on it and lets it go if the exit is missed.
            scheduleEchoHide(after: 1)
        } else if isCommandEchoVisible {
            scheduleEchoHide(after: echoTimeLeft)
        }
    }

    /// A volume or brightness bar has somewhere to show.
    private var canShowLevels: Bool {
        presentation == .idle && !(isCommandEchoVisible && displayedEcho.isImportant)
    }

    private func dismissEcho() {
        isEchoHovered = false
        scheduleEchoHide(after: 0)
    }

    /// HUDs that a click acts on; hovering them must not open the dashboard,
    /// or it would take their place just before the click lands.
    private var isInteractiveEchoVisible: Bool {
        guard isCommandEchoVisible else { return false }
        switch displayedEcho {
        case .screenshotPreview, .downloadFinished, .upcomingEvent, .rain, .agentFinished, .agentWaiting, .agentPermission, .updateAvailable, .request,
             .notification, .timerFinished: return true
        default: return false
        }
    }

    private func dashboardSectionLabel(_ section: DashboardSection) -> String {
        switch section {
        case .home: localized("Ana", "Home")
        case .agents: localized("Ajanlar", "Agents")
        case .calendar: localized("Takvim", "Calendar")
        case .timer: localized("Zamanlayıcı", "Timer")
        case .shelf: localized("Dosya Rafı", "File Shelf")
        case .clipboard: localized("Pano", "Clipboard")
        case .notifications: localized("Bildirimler", "Notifications")
        case .shortcuts: localized("Kısayollar", "Shortcuts")
        }
    }

    private func dashboardLongDate(_ date: Date) -> String {
        ViewCache.formatter("long-" + (settings.language == .turkish ? "tr" : "en")) {
            $0.locale = Locale(identifier: settings.language == .turkish ? "tr_TR" : "en_US")
            $0.dateStyle = .long
        }.string(from: date)
    }

    private func openCalendar() {
        openApplication(bundleIdentifier: "com.apple.iCal")
    }

    private func openClock() {
        openApplication(bundleIdentifier: "com.apple.clock")
    }

    private func openApplication(bundleIdentifier: String) {
        guard let url = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: bundleIdentifier
        ) else { return }

        NSWorkspace.shared.open(url)
    }

    private func dashboardWeekday(_ date: Date) -> String {
        ViewCache.formatter("weekday-" + (settings.language == .turkish ? "tr" : "en")) {
            $0.locale = Locale(identifier: settings.language == .turkish ? "tr_TR" : "en_US")
            $0.dateFormat = "EEEE"
        }.string(from: date)
    }

    private func dashboardDate(_ date: Date) -> String {
        formatted(date, template: "d MMM")
    }

    private func dashboardTime(_ date: Date) -> String {
        ViewCache.formatter("time") {
            $0.locale = .autoupdatingCurrent
            $0.timeStyle = .short
        }.string(from: date)
    }

    private var sourceBadge: some View {
        Button(action: mediaManager.openSourceApplication) {
            HStack(spacing: 4) {
                Image(systemName: sourceSymbolName)
                    .font(.system(size: 9, weight: .bold))
                Text(sourceShortName)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(primaryColor.opacity(0.72))
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(primaryColor.opacity(0.09)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(mediaManager.source == .none)
        .opacity(mediaManager.source == .none ? 0.5 : 1)
        .accessibilityLabel(Text(openSourceLabel))
        .help(openSourceLabel)
    }

    private var sourceSymbolName: String {
        switch mediaManager.source {
        case .appleMusic: "music.note"
        case .spotify: "waveform"
        case .youtubeMusic: "play.circle.fill"
        case .none: "hifispeaker.fill"
        }
    }

    private var sourceShortName: String {
        switch mediaManager.source {
        case .appleMusic: "Music"
        case .spotify: "Spotify"
        case .youtubeMusic: "YT Music"
        case .none: localized("Medya", "Media")
        }
    }

    private var openSourceLabel: String {
        switch mediaManager.source {
        case .appleMusic:
            localized("Music'te aç", "Open in Music")
        case .spotify:
            localized("Spotify'da aç", "Open in Spotify")
        case .youtubeMusic:
            localized("YouTube Music'i aç", "Open YouTube Music")
        case .none:
            localized("Medya uygulamasını aç", "Open media app")
        }
    }

    private func playbackControls(compact: Bool) -> some View {
        let height: CGFloat = compact ? 30 : 34
        return HStack(spacing: 4) {
            compactPlaybackModeButton(
                height: height,
                icon: "shuffle",
                label: mediaManager.isShuffleEnabled
                    ? localized("Karışık çalmayı kapat", "Turn shuffle off")
                    : localized("Karışık çal", "Shuffle"),
                isActive: mediaManager.isShuffleEnabled,
                action: mediaManager.toggleShuffle
            )

            compactMediaControlButton(
                height: height,
                icon: "backward.fill",
                label: localized("Önceki parça", "Previous track"),
                action: { skipTrack(.previous) }
            )

            Button(action: mediaManager.togglePlayPause) {
                Image(systemName: mediaManager.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(panelColor)
                    .frame(width: height, height: height)
                    .background(Circle().fill(primaryColor))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(mediaManager.isPlaying ? localized("Duraklat", "Pause") : localized("Çal", "Play")))
            .disabled(!mediaManager.hasActiveTrack)
            .opacity(mediaManager.hasActiveTrack ? 1 : 0.45)

            compactMediaControlButton(
                height: height,
                icon: "forward.fill",
                label: localized("Sonraki parça", "Next track"),
                action: { skipTrack(.next) }
            )

            compactPlaybackModeButton(
                height: height,
                icon: mediaManager.repeatMode == .one
                    ? "repeat.1"
                    : "repeat",
                label: repeatControlLabel,
                isActive: mediaManager.repeatMode != .off,
                action: mediaManager.cycleRepeatMode
            )
        }
    }

    private var repeatControlLabel: String {
        switch mediaManager.repeatMode {
        case .off:
            localized("Tekrarı aç", "Turn repeat on")
        case .all:
            localized("Tümünü tekrarla", "Repeat all")
        case .one:
            localized("Bir parçayı tekrarla", "Repeat one")
        }
    }

    private var progressSection: some View {
        VStack(spacing: 3) {
            NotchSlider(
                value: normalizedProgress,
                fill: primaryColor.opacity(0.92),
                track: primaryColor.opacity(0.14),
                onChange: { fraction in
                    scrubValue = fraction * max(mediaManager.duration, 0)
                },
                onEditingChanged: { editing in
                    isScrubbing = editing
                    updateInteraction(editing)

                    if !editing, mediaManager.duration > 0 {
                        mediaManager.seek(to: scrubValue)
                    }
                }
            )
            .disabled(mediaManager.duration <= 0)
            .accessibilityLabel(Text(localized("Şarkının ilerleyişi", "Playback progress")))

            HStack {
                Text(formatTime(isScrubbing ? scrubValue : playbackTime))
                Spacer()
                Text(remainingTimeText)
            }
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(primaryColor.opacity(0.5))
        }
    }

    private var volumeSection: some View {
        let volume = mediaManager.hasVolumeControl ? min(max(mediaManager.volume, 0), 1) : 1

        return HStack(spacing: 7) {
            Image(systemName: volumeSymbol(for: volume))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.6))
                .frame(width: 18, alignment: .leading)
                .accessibilityHidden(true)

            NotchSlider(
                value: volume,
                fill: primaryColor.opacity(0.85),
                track: primaryColor.opacity(0.14),
                onChange: mediaManager.setVolume,
                onEditingChanged: updateInteraction
            )
            .accessibilityLabel(Text(localized("Ses düzeyi", "System volume")))
        }
        // Most displays set their own volume; a slider that springs back
        // would look broken.
        .allowsHitTesting(mediaManager.hasVolumeControl)
        .opacity(mediaManager.hasVolumeControl ? 1 : 0.35)
        .overlay {
            if !mediaManager.hasVolumeControl {
                Color.clear
                    .contentShape(Rectangle())
                    .help(localized("Bu çıkışın sesi Mac'ten ayarlanmıyor; kendi düğmesini kullan.", "This output's volume can't be set from the Mac; use its own controls."))
            }
        }
    }

    private func volumeSymbol(for volume: Double) -> String {
        switch volume {
        case ..<0.001: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    // MARK: - Reusable Components

    @ViewBuilder
    private func artwork(size: CGFloat, cornerRadius: CGFloat) -> some View {
        Group {
            if let image = mediaManager.artwork {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    primaryColor.opacity(0.08)

                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.34, weight: .medium))
                        .foregroundStyle(primaryColor.opacity(0.48))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(
            RoundedRectangle(
                cornerRadius: cornerRadius,
                style: .continuous
            )
        )
        .overlay {
            RoundedRectangle(
                cornerRadius: cornerRadius,
                style: .continuous
            )
            .stroke(primaryColor.opacity(0.12), lineWidth: 0.5)
        }
        .matchedGeometryEffect(id: "artwork", in: artworkNamespace)
        .accessibilityHidden(true)
    }

    private func sourceArtwork(
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        Button(action: mediaManager.openSourceApplication) {
            artwork(size: size, cornerRadius: cornerRadius)
        }
        .buttonStyle(.plain)
        .disabled(mediaManager.source == .none)
        .accessibilityLabel(Text(openSourceLabel))
        .help(openSourceLabel)
    }

    private func compactMediaControlButton(
        height: CGFloat = 34,
        icon: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(primaryColor.opacity(0.88))
                .frame(width: 30, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!mediaManager.hasActiveTrack)
        .opacity(mediaManager.hasActiveTrack ? 1 : 0.45)
        .accessibilityLabel(Text(label))
        .help(label)
    }

    /// Shuffle and repeat: not every player lets them be set from outside.
    private var canChangePlaybackMode: Bool {
        mediaManager.hasActiveTrack && mediaManager.source.supportsShuffleAndRepeat
    }

    private func compactPlaybackModeButton(
        height: CGFloat = 34,
        icon: String,
        label: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(
                    isActive ? accent : primaryColor.opacity(0.62)
                )
                .frame(width: 28, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canChangePlaybackMode)
        .opacity(canChangePlaybackMode ? 1 : 0.3)
        .accessibilityLabel(Text(label))
        .accessibilityValue(
            Text(isActive ? localized("Açık", "On") : localized("Kapalı", "Off"))
        )
        .help(label)
    }

    // MARK: - Interaction and State

    private func handleContinuousHover(_ phase: HoverPhase) {
        switch phase {
        case .active:
            isPointerInside = true
            hoverTask?.cancel()

            guard presentation == .idle,
                  !isPinned,
                  !isInteracting,
                  !isInteractiveEchoVisible else {
                return
            }

            if settings.activationMode == .hover {
                isTemporaryTrackPreview = false
                schedulePresentation(.expanded)
            }

        case .ended:
            isPointerInside = false
            hoverTask?.cancel()

            guard !isPinned, !isInteracting else { return }
            guard presentation == .expanded else { return }

            if settings.activationMode != .click || isTemporaryTrackPreview {
                schedulePresentation(.idle)
            }
        }
    }

    private func showTrackChangePreviewIfNeeded() {
        guard settings.showOnTrackChange,
              mediaManager.hasActiveTrack,
              !isPinned else {
            return
        }

        let direction: MediaSkipDirection?
        if let pendingSkipDirection {
            direction = pendingSkipDirection
        } else if case .mediaSkip(let recentDirection) = commandEchoManager.event {
            direction = recentDirection
        } else {
            direction = nil
        }
        pendingSkipDirection = nil
        commandEchoManager.showTrackChanged(trackTitle, direction: direction)
    }

    private func skipTrack(_ direction: MediaSkipDirection) {
        pendingSkipDirection = direction
        commandEchoManager.showMediaSkip(direction)
        switch direction {
        case .previous: mediaManager.previousTrack()
        case .next: mediaManager.nextTrack()
        }
    }

    private func schedulePresentation(_ state: NotchPresentationState) {
        hoverTask?.cancel()
        let delaySeconds = state == .expanded
            ? 0.08
            : settings.collapseDelay
        let delay = UInt64(delaySeconds * 1_000_000_000)

        hoverTask = Task { @MainActor in
            do {
                try await Task<Never, Never>.sleep(nanoseconds: delay)
            } catch {
                return
            }

            guard !Task.isCancelled, !isPinned, !isInteracting else {
                return
            }

            // Resizing the centered panel can briefly emit a false hover exit,
            // especially near its right edge. Trust the pointer's real screen
            // position once the resize animation has settled before collapsing.
            if state == .idle, isPointerInsideFloatingWindow {
                isPointerInside = true
                return
            }

            // The mirror case: after a collapse the panel shrinks under a
            // pointer that hasn't moved, which reports a hover and would
            // reopen it at once. Only expand over the island's resting frame.
            if state == .expanded, !isPointer(insideFrameOf: preferredSize) {
                return
            }

            setPresentation(state)
        }
    }

    private var isPointerInsideFloatingWindow: Bool {
        isPointer(insideFrameOf: layout.size(for: .expanded))
    }

    /// Checks the real pointer position against the frame the panel settles
    /// at for `size`, ignoring any resize animation still in flight.
    private func isPointer(insideFrameOf size: CGSize) -> Bool {
        guard let window = NSApp.windows.first(where: {
            $0.identifier?.rawValue == "isloFloatingNotch"
        }), let screen = window.screen ?? NSScreen.main else {
            return isPointerInside
        }

        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.maxY - size.height,
            width: size.width,
            height: size.height
        )

        return frame
            .insetBy(dx: -4, dy: -4)
            .contains(NSEvent.mouseLocation)
    }

    private func updateInteraction(_ active: Bool) {
        isInteracting = active

        if !active, !isPinned, !isPointerInside {
            schedulePresentation(.idle)
        }
    }

    private func setPresentation(_ newValue: NotchPresentationState) {
        guard newValue != presentation else { return }

        if newValue == .idle {
            autoClearPicker = nil
            showsForecast = false
            openForecastDay = nil
            hoveredNavigationItem = nil
            // A drag cut short by closing never reports its end.
            isInteracting = false
            isScrubbing = false
            trackChangeTask?.cancel()
            isTemporaryTrackPreview = false
            showsOutputPicker = false
            if let pending = pendingEventAlert {
                pendingEventAlert = nil
                if pending.start > Date() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        commandEchoManager.showUpcomingEvent(pending)
                    }
                }
            } else if let held = heldEcho {
                // An alert that came while the dashboard was open, if it is
                // still fresh.
                heldEcho = nil
                if Date().timeIntervalSince(held.at) < 60 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        showEcho(held.kind)
                    }
                }
            }
        } else {
            // Opening replaces a system-change HUD instead of stretching it.
            commandEchoTask?.cancel()
            isEchoHovered = false
            if isCommandEchoVisible,
               settings.dashboardNotificationsEnabled,
               case .notification = displayedEcho {
                dashboardSection = .notifications
            }
            // Selecting the tab marks them read; opening onto it already
            // selected must too.
            if dashboardSection == .notifications { notificationMonitor.markAllRead() }
            if dashboardSection == .shelf { fileShelfManager.revalidate() }
        }

        withAnimation(presentationAnimation) {
            presentation = newValue
            expansionProgress = newValue == .expanded ? 1 : 0
            if newValue == .expanded { isCommandEchoVisible = false }
        }
        resizeSurface(to: preferredSize, animation: presentationAnimation)

        if newValue == .expanded {
            startAutoCloseWatch()
        } else {
            stopAutoCloseWatch()
            NotificationCenter.default.post(name: .isloDidCollapse, object: nil)
        }
    }

    /// The open notch closes by itself once the pointer has been on it and
    /// left, whatever opened it: a click, a HUD, a file dropped on the shelf.
    /// A click anywhere else closes it too. Hover events alone miss the exit
    /// after a drop or under a panel that resized beneath a still pointer, so
    /// the real pointer position is checked a few times a second while open.
    private func startAutoCloseWatch() {
        stopAutoCloseWatch()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { _ in
            // Global monitors only see clicks that go to other apps.
            Task { @MainActor in
                guard presentation == .expanded,
                      !isPointer(insideFrameOf: preferredSize) else { return }
                closeOpenNotch()
            }
        }
        // A click in one of islo.'s own windows (Settings) counts too; a
        // menu's or a popover's window belongs to the notch.
        ownWindowClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            if let window = event.window, window.level == .normal {
                Task { @MainActor in
                    if presentation == .expanded { closeOpenNotch() }
                }
            }
            return event
        }
        autoCloseTask = Task { @MainActor in
            var hasVisited = false
            var outsideSince: Date?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, presentation == .expanded else { return }
                if isPointer(insideFrameOf: preferredSize) {
                    hasVisited = true
                    outsideSince = nil
                    continue
                }
                // "On click" closes on a click elsewhere. A button held
                // down is a drag on its way out (a shelf file, a screenshot)
                // or a slider being pulled past the edge.
                guard hasVisited,
                      settings.activationMode != .click,
                      !isInteracting,
                      !isMenuOpen,
                      NSEvent.pressedMouseButtons == 0 else {
                    outsideSince = nil
                    continue
                }
                let since = outsideSince ?? Date()
                outsideSince = since
                if Date().timeIntervalSince(since) >= settings.collapseDelay {
                    closeOpenNotch()
                    return
                }
            }
        }
    }

    private func stopAutoCloseWatch() {
        autoCloseTask?.cancel()
        autoCloseTask = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let ownWindowClickMonitor {
            NSEvent.removeMonitor(ownWindowClickMonitor)
            self.ownWindowClickMonitor = nil
        }
    }

    private func closeOpenNotch() {
        hoverTask?.cancel()
        isPinned = false
        setPresentation(.idle)
    }

    /// Animates the visible surface to `target`. The window jumps straight
    /// to a size that holds both the old and the new surface, then settles
    /// once the animation is over. Never animating the window keeps the
    /// notch attached to the top edge and avoids AppKit layout loops.
    private func resizeSurface(to target: CGSize, animation: Animation?) {
        let envelope = CGSize(
            width: max(surfaceSize.width, target.width),
            height: max(surfaceSize.height, target.height)
        )
        onPreferredSizeChange(windowSize(for: envelope, margin: windowMargin), false)

        if target != surfaceSize {
            isIdleSurfaceConcealed = false
        }
        withAnimation(animation) {
            surfaceSize = target
        }

        windowSettleTask?.cancel()
        windowSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            onPreferredSizeChange(windowSize(for: target, margin: windowMargin), false)
            isIdleSurfaceConcealed = true
        }
    }

    private func windowSize(for surface: CGSize, margin: CGFloat) -> CGSize {
        CGSize(width: surface.width + margin * 2, height: surface.height + margin)
    }

    /// Shows the wings as soon as music plays; hides them only after a short
    /// pause so skipping tracks doesn't make the notch flicker.
    private func updateIdleWings(isPlaying: Bool) {
        idleWingsTask?.cancel()
        guard !isPlaying else {
            setIdleWings(true)
            return
        }
        idleWingsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            setIdleWings(false)
        }
    }

    /// Re-fits the closed notch after what its wings show has changed.
    private func refreshIdleSurface() {
        guard presentation == .idle,
              !isCommandEchoVisible,
              !isFileDropHUDVisible else { return }
        let wingsAnimation: Animation = reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.3, dampingFraction: 0.82)
        resizeSurface(to: preferredSize, animation: wingsAnimation)
    }

    private func setIdleWings(_ visible: Bool) {
        guard visible != showsIdleWings else { return }
        // A quicker spring than opening the dashboard: the wings are a small
        // change and should follow playback immediately.
        let wingsAnimation: Animation = reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.3, dampingFraction: 0.82)
        withAnimation(wingsAnimation) {
            showsIdleWings = visible
        }
        guard presentation == .idle,
              !isCommandEchoVisible,
              !isFileDropHUDVisible else { return }
        resizeSurface(to: preferredSize, animation: wingsAnimation)
    }

    // MARK: - Derived Values

    private var preferredSize: CGSize {
        if isFileDropHUDVisible { return fileDropPreferredSize }
        if isCommandEchoVisible { return commandEchoPreferredSize }
        return basePreferredSize
    }

    private var basePreferredSize: CGSize {
        if presentation == .idle, idleActivity == .privacy, layout.hasCameraHousing {
            return CGSize(
                width: layout.cameraHousingWidth + idleWingWidth * 2,
                height: layout.notchBandHeight
            )
        }
        return layout.size(for: presentation, idleMode: effectiveIdleMode)
    }

    /// Visible Island means "visible while music plays"; otherwise the notch
    /// rests at the size of the camera housing.
    /// Music respects Hidden Mini; a running timer and the camera/mic
    /// indicator are things the user asked to see, so they show anyway.
    private var effectiveIdleMode: NotchIdleMode {
        switch idleActivity {
        case .none: .hiddenMini
        case .timer, .download, .privacy, .agent: .visibleIsland
        case .music: settings.notchIdleMode == .hiddenMini ? .hiddenMini : .visibleIsland
        }
    }

    private var commandEchoPreferredSize: CGSize {
        // A notification with its content gets a second row under the
        // camera housing for the title and message.
        if case .notification = displayedEcho,
           settings.notificationPreviewStyle == .content {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 340, 520), layout.screenWidth - 24)
                : min(440, layout.screenWidth - 24)
            let height = layout.hasCameraHousing ? layout.notchBandHeight + 46 : 76
            return CGSize(width: width, height: height)
        }
        if case .rain = displayedEcho {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 330, 510), layout.screenWidth - 24)
                : min(430, layout.screenWidth - 24)
            let height = (layout.hasCameraHousing ? layout.notchBandHeight : 34) + 56
            return CGSize(width: width, height: height)
        }
        if case .request(let item) = displayedEcho {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 380, 560), layout.screenWidth - 24)
                : min(480, layout.screenWidth - 24)
            let band: CGFloat = layout.hasCameraHousing ? layout.notchBandHeight : 40
            // A call in progress only needs the band beside the camera.
            return CGSize(width: width, height: item.isOngoingCall ? band : band + 52)
        }
        if case .agentPermission = displayedEcho {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 380, 560), layout.screenWidth - 24)
                : min(480, layout.screenWidth - 24)
            let height = (layout.hasCameraHousing ? layout.notchBandHeight : 34) + 92
            return CGSize(width: width, height: height)
        }
        if case .agentFinished(let session) = displayedEcho, !session.note.isEmpty {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 380, 560), layout.screenWidth - 24)
                : min(480, layout.screenWidth - 24)
            return CGSize(width: width, height: (layout.hasCameraHousing ? layout.notchBandHeight : 34) + 66)
        }
        if case .screenshotPreview = displayedEcho {
            let width = layout.hasCameraHousing
                ? min(max(layout.cameraHousingWidth + 350, 530), layout.screenWidth - 24)
                : min(460, layout.screenWidth - 24)
            let height = layout.hasCameraHousing ? layout.notchBandHeight + 104 : 132
            return CGSize(width: width, height: height)
        }
        let extensionWidth: CGFloat
        switch displayedEcho {
        case .trackChanged: extensionWidth = 380
        case .timerFinished: extensionWidth = 330
        case .upcomingEvent: extensionWidth = 400
        case .headphones: extensionWidth = 430
        case .power: extensionWidth = 330
        case .privacy: extensionWidth = 360
        case .downloadFinished: extensionWidth = 420
        case .agentFinished, .agentWaiting: extensionWidth = 470
        case .updateAvailable: extensionWidth = 420
        case .mediaSkip: extensionWidth = 260
        default: extensionWidth = 300
        }
        let width = layout.hasCameraHousing
            ? min(max(layout.cameraHousingWidth + extensionWidth, 410), layout.screenWidth - 24)
            : min(390, layout.screenWidth - 24)
        let height = layout.hasCameraHousing
            ? layout.notchBandHeight
            : 40
        return CGSize(width: width, height: height)
    }

    /// Compact, like the reference: a zone just wide enough for two tiles,
    /// hanging under the camera housing.
    private var fileDropPreferredSize: CGSize {
        let width = layout.hasCameraHousing
            ? min(max(layout.cameraHousingWidth + 122, 300), layout.screenWidth - 24)
            : min(300, layout.screenWidth - 24)
        let height = layout.hasCameraHousing
            ? layout.notchBandHeight + 106
            : 114
        return CGSize(width: width, height: height)
    }

    /// The shoulder curves pull the body in from both panel edges; content
    /// must start inside that inset to stay visible.
    private var bodyInset: CGFloat {
        AdaptiveNotchShape.topFilletRadius(
            progress: expansionProgress,
            size: preferredSize
        )
    }

    private var bodyBottomRadius: CGFloat {
        AdaptiveNotchShape.bottomRadius(
            progress: expansionProgress,
            size: preferredSize
        )
    }

    /// Edge padding that never drops below the original flat-edge value.
    private func bodyPadding(_ minimum: CGFloat, gap: CGFloat) -> CGFloat {
        max(minimum, bodyInset + gap)
    }

    /// Resting and hidden: nothing is drawn, only the pointer is sensed.
    private var isSurfaceConcealed: Bool {
        isHiddenMiniIdle && isIdleSurfaceConcealed
            && !isCommandEchoVisible && !isFileDropHUDVisible
    }

    private var isHiddenMiniIdle: Bool {
        effectiveIdleMode == .hiddenMini &&
            presentation == .idle
    }

    private var notchShape: AdaptiveNotchShape {
        AdaptiveNotchShape(
            layout: layout,
            expansionProgress: expansionProgress
        )
    }

    private var notchBackground: some View {
        notchShape.fill(panelColor.opacity(panelOpacity))
    }

    /// The dashboard is always a dark surface, like the notch it grows from.
    private var primaryColor: Color { .white }

    private var accent: Color { settings.accentTheme.color }

    /// Turkish capitals keep their dots: "PAZARTESİ", not "PAZARTESI".
    private var interfaceLocale: Locale {
        Locale(identifier: settings.language == .turkish ? "tr_TR" : "en_US")
    }

    private var panelColor: Color { .black }

    /// Solid, like the notch it stands for, with or without a camera housing.
    private var panelOpacity: Double { 1 }

    private var presentationAnimation: Animation {
        if reduceMotion {
            return .easeOut(duration: 0.12)
        }

        return .spring(
            response: 0.46,
            dampingFraction: 0.86,
            blendDuration: 0.12
        )
    }

    private var playbackTime: Double {
        min(max(mediaManager.playbackPosition, 0), max(mediaManager.duration, 0))
    }

    private var normalizedProgress: Double {
        guard mediaManager.duration > 0 else { return 0 }
        return min(max(scrubValue / mediaManager.duration, 0), 1)
    }

    private var remainingTimeText: String {
        guard mediaManager.duration > 0 else { return "--:--" }
        let current = isScrubbing ? scrubValue : playbackTime
        return "-\(formatTime(max(mediaManager.duration - current, 0)))"
    }

    private var trackTitle: String {
        mediaManager.trackName.isEmpty
            ? localized("Çalan bir şey yok", "Nothing playing")
            : mediaManager.trackName
    }

    private var artistTitle: String {
        mediaManager.artistName
    }

    private func localized(_ turkish: String, _ english: String) -> String {
        settings.language.value(turkish: turkish, english: english)
    }

    private var compactAccessibilityText: String {
        if idleActivity == .timer {
            return localized("Zamanlayıcı, kalan \(focusTimerManager.formattedTime)", "Timer, \(focusTimerManager.formattedTime) left")
        }
        if idleActivity == .download {
            let percent = Int((downloadMonitor.overallFraction * 100).rounded())
            return localized("İndiriliyor, yüzde \(percent)", "Downloading, \(percent) percent")
        }
        if idleActivity == .privacy {
            let usage = privacyMonitor.usage
            return [usage.appName, privacyDetailText(usage)].compactMap { $0 }.joined(separator: ", ")
        }
        if idleActivity == .agent {
            return agentHub.waitingCount > 0
                ? localized("Bir ajan seni bekliyor", "An agent is waiting for you")
                : localized("Ajan çalışıyor", "An agent is working")
        }
        guard mediaManager.hasActiveTrack else {
            return localized("islo. Çalan bir şey yok.", "islo. Nothing is playing.")
        }

        let state = mediaManager.isPlaying ? localized("Çalıyor", "Playing") : localized("Duraklatıldı", "Paused")
        return "\(trackTitle), \(artistTitle). \(state)."
    }

    private func formatTime(_ time: TimeInterval) -> String {
        guard time.isFinite, time >= 0 else { return "0:00" }

        let totalSeconds = Int(time.rounded(.down))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(
                format: "%d:%02d:%02d",
                hours,
                minutes,
                seconds
            )
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// A single continuously animatable silhouette keeps its top edge attached to
/// the physical camera housing while its shoulders, width, and lower corners
/// expand. This avoids visually swapping between unrelated compact/expanded
/// paths and makes the camera housing itself appear to become islo. A display
/// without a notch gets the same profile hanging from its top edge, so islo.
/// looks like a notch there too and its corners never cut into the content.
private struct AdaptiveNotchShape: Shape {
    let layout: NotchLayout
    var expansionProgress: CGFloat

    var animatableData: CGFloat {
        get { expansionProgress }
        set { expansionProgress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let progress = min(max(expansionProgress, 0), 1)
        return cameraConnectedPath(in: rect, progress: progress)
    }

    private func cameraConnectedPath(
        in rect: CGRect,
        progress: CGFloat
    ) -> Path {
        let fillet = Self.topFilletRadius(progress: progress, size: rect.size)
        let bottomRadius = Self.bottomRadius(progress: progress, size: rect.size)
        let bodyLeft = rect.minX + fillet
        let bodyRight = rect.maxX - fillet

        // Like the physical notch: the top edge meets the display edge, a
        // small concave fillet turns it straight down, and the lower corners
        // are convex. Tangent arcs keep every joint perfectly smooth.
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addArc(
            tangent1End: CGPoint(x: bodyRight, y: rect.minY),
            tangent2End: CGPoint(x: bodyRight, y: rect.maxY),
            radius: fillet
        )
        path.addArc(
            tangent1End: CGPoint(x: bodyRight, y: rect.maxY),
            tangent2End: CGPoint(x: bodyLeft, y: rect.maxY),
            radius: bottomRadius
        )
        path.addArc(
            tangent1End: CGPoint(x: bodyLeft, y: rect.maxY),
            tangent2End: CGPoint(x: bodyLeft, y: rect.minY),
            radius: bottomRadius
        )
        path.addArc(
            tangent1End: CGPoint(x: bodyLeft, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.minY),
            radius: fillet
        )
        path.closeSubpath()

        return path
    }

    /// Radius of the concave top fillets, which is also how far each side of
    /// the body sits inside the panel edge. The view pads content by it.
    static func topFilletRadius(progress: CGFloat, size: CGSize) -> CGFloat {
        let progress = min(max(progress, 0), 1)
        return max(0, min(6 + (14 - 6) * progress, size.width / 6, size.height / 3))
    }

    static func bottomRadius(progress: CGFloat, size: CGSize) -> CGFloat {
        let progress = min(max(progress, 0), 1)
        let fillet = topFilletRadius(progress: progress, size: size)
        return max(0, min(
            10 + (28 - 10) * progress,
            (size.width - fillet * 2) / 2,
            size.height - fillet
        ))
    }
}

/// A thin capsule slider that matches the notch better than the system
/// slider's large white knob; it thickens under the pointer.
private struct NotchSlider: View {
    var value: Double
    var fill: Color
    var track: Color
    var onChange: (Double) -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let fraction = min(max(value, 0), 1)
            let isActive = isEnabled && (isHovered || isDragging)

            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule()
                    .fill(fill)
                    .frame(width: max(width * fraction, isActive ? 6 : 4))
            }
            .frame(height: isActive ? 6 : 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged(true)
                        }
                        onChange(min(max(gesture.location.x / width, 0), 1))
                    }
                    .onEnded { gesture in
                        onChange(min(max(gesture.location.x / width, 0), 1))
                        isDragging = false
                        onEditingChanged(false)
                    }
            )
            .onHover { hovering in isHovered = hovering }
            .animation(.easeOut(duration: 0.15), value: isActive)
        }
        .frame(height: 14)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement()
        .accessibilityValue(Text("\(Int((min(max(value, 0), 1) * 100).rounded())) %"))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : -0.05
            onEditingChanged(true)
            onChange(min(max(value + step, 0), 1))
            onEditingChanged(false)
        }
    }
}

/// A battery outline that fills to its level when it appears; charging
/// fills it green with a pulsing bolt.
private struct BatteryGlyph: View {
    let level: Int
    let isCharging: Bool
    @State private var shownLevel: Double = 0
    @State private var pulse = false

    var body: some View {
        let fill: Color = isCharging ? .green : (level <= 20 ? .red : .white)
        HStack(spacing: 1.5) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .stroke(Color.white.opacity(0.55), lineWidth: 1.2)
                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                    .fill(fill)
                    .frame(width: max(2, 22 * shownLevel))
                    .padding(2.2)
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.5), radius: 1)
                        .scaleEffect(pulse ? 1.18 : 0.88)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 27, height: 13)
            Capsule()
                .fill(Color.white.opacity(0.55))
                .frame(width: 2, height: 5)
        }
        .onAppear {
            withAnimation(.spring(response: 0.9, dampingFraction: 0.85).delay(0.1)) {
                shownLevel = Double(level) / 100
            }
            if isCharging {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Quarter-hour rain for the next two hours, as bars that grow with the
/// amount.
private struct RainBars: View {
    let slots: [Double]

    var body: some View {
        GeometryReader { geometry in
            let count = max(slots.count, 1)
            let spacing: CGFloat = 4
            let width = (geometry.size.width - spacing * CGFloat(count - 1)) / CGFloat(count)
            HStack(alignment: .bottom, spacing: spacing) {
                ForEach(Array(slots.enumerated()), id: \.offset) { _, amount in
                    let level = min(max(amount / 1.5, 0), 1)
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(amount >= 0.1
                              ? Color(red: 0.4, green: 0.68, blue: 1).opacity(0.55 + level * 0.45)
                              : Color.white.opacity(0.14))
                        .frame(width: max(width, 1), height: max(3, geometry.size.height * level))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomLeading)
        }
        .accessibilityHidden(true)
    }
}

/// Green for the camera, orange for the microphone, as macOS uses them.
private struct PrivacyDots: View {
    let usage: PrivacyUsage
    var size: CGFloat = 7

    var body: some View {
        HStack(spacing: size * 0.45) {
            if usage.camera { dot(.green) }
            if usage.microphone { dot(.orange) }
        }
        .accessibilityHidden(true)
    }

    private func dot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(0.8), radius: size * 0.4)
    }
}

/// An icon that rings a few times when it appears, like an alarm.
private struct RingingSymbol: View {
    let symbol: String
    let tint: Color
    @State private var angle: Double = 0

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(tint)
            .rotationEffect(.degrees(angle), anchor: .top)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.09).repeatCount(9, autoreverses: true)) {
                    angle = 16
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.5)) { angle = 0 }
                }
            }
    }
}

private struct AnimatedPercentText: View, Animatable {
    var value: Double
    /// "%64" in Turkish, "64%" in English.
    var isTurkish = false

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View {
        let percent = Int((value * 100).rounded())
        Text(isTurkish ? "%\(percent)" : "\(percent)%")
    }
}

/// Things view bodies ask for again and again: date formatters and app
/// icons are costly to make and never change while islo. runs.
@MainActor
private enum ViewCache {
    private static var formatters: [String: DateFormatter] = [:]
    private static var relativeFormatters: [Bool: RelativeDateTimeFormatter] = [:]

    /// "5 dk önce": rows ask for it every second, so one per language.
    static func relativeFormatter(turkish: Bool) -> RelativeDateTimeFormatter {
        if let formatter = relativeFormatters[turkish] { return formatter }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: turkish ? "tr_TR" : "en_US")
        formatter.unitsStyle = .short
        relativeFormatters[turkish] = formatter
        return formatter
    }
    private static var icons = NSCache<NSString, NSImage>()

    static func formatter(_ key: String, configure: (DateFormatter) -> Void) -> DateFormatter {
        if let formatter = formatters[key] { return formatter }
        let formatter = DateFormatter()
        configure(formatter)
        formatters[key] = formatter
        return formatter
    }

    static func appIcon(bundleIdentifier: String) -> NSImage? {
        let key = "app:\(bundleIdentifier)" as NSString
        if let icon = icons.object(forKey: key) { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons.setObject(icon, forKey: key)
        return icon
    }

    static func fileIcon(path: String) -> NSImage {
        let key = "file:\(path)" as NSString
        if let icon = icons.object(forKey: key) { return icon }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(icon, forKey: key)
        return icon
    }

    static func runningAppIcon(named name: String) -> NSImage? {
        let plain = name.withoutDirectionMarks
        let key = "running:\(plain)" as NSString
        if let icon = icons.object(forKey: key) { return icon }
        guard let icon = NSWorkspace.shared.runningApplications
            .first(where: { ($0.localizedName ?? "").withoutDirectionMarks == plain })?.icon else {
            return nil
        }
        icons.setObject(icon, forKey: key)
        return icon
    }
}

private struct PlaybackWaveform: View {
    let isPlaying: Bool
    let color: Color
    var scale: CGFloat = 1

    var body: some View {
        WaveformLayers(isPlaying: isPlaying, color: NSColor(color), scale: scale)
            .frame(width: 22 * scale, height: 18 * scale)
            .accessibilityHidden(true)
    }
}

/// Four bars moved by Core Animation. The render server runs the motion,
/// so a song playing costs islo. nothing per frame; redrawing the bars in
/// SwiftUI twenty times a second kept a whole core about an eighth busy.
private struct WaveformLayers: NSViewRepresentable {
    let isPlaying: Bool
    let color: NSColor
    let scale: CGFloat

    func makeNSView(context: Context) -> WaveformView { WaveformView(scale: scale) }

    func updateNSView(_ view: WaveformView, context: Context) {
        view.update(isPlaying: isPlaying, color: color)
    }

    final class WaveformView: NSView {
        private let bars: [CALayer] = (0..<4).map { _ in CALayer() }
        private var isPlaying = false
        private let scale: CGFloat
        private var barWidth: CGFloat { 2.5 * scale }
        private var spacing: CGFloat { 2 * scale }
        private var restingHeight: CGFloat { 4 * scale }

        init(scale: CGFloat) {
            self.scale = scale
            super.init(frame: .zero)
            wantsLayer = true
            bars.forEach { bar in
                bar.cornerRadius = barWidth / 2
                layer?.addSublayer(bar)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            let total = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * spacing
            let startX = (bounds.width - total) / 2
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, bar) in bars.enumerated() {
                bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: restingHeight)
                bar.position = CGPoint(
                    x: startX + CGFloat(index) * (barWidth + spacing) + barWidth / 2,
                    y: bounds.midY
                )
            }
            CATransaction.commit()
        }

        /// A window that comes back on screen has dropped its animations.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, isPlaying { startAnimating() }
        }

        func update(isPlaying: Bool, color: NSColor) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bars.forEach { $0.backgroundColor = color.cgColor }
            CATransaction.commit()
            guard isPlaying != self.isPlaying else { return }
            self.isPlaying = isPlaying
            if isPlaying { startAnimating() } else { bars.forEach { $0.removeAnimation(forKey: "wave") } }
        }

        private func startAnimating() {
            for (index, bar) in bars.enumerated() {
                let wave = CAKeyframeAnimation(keyPath: "bounds.size.height")
                // One sine sweep, each bar a little behind the last.
                let steps = 24
                let offset = Double(index) * 1.35
                wave.values = (0...steps).map { step in
                    let phase = Double(step) / Double(steps) * 2 * .pi
                    return (5 + (sin(phase + offset) + 1) / 2 * 10) * scale
                }
                wave.duration = 2 * .pi / 7
                wave.repeatCount = .infinity
                wave.calculationMode = .linear
                wave.isRemovedOnCompletion = false
                bar.add(wave, forKey: "wave")
            }
        }
    }
}

/// An SF Symbol that fades in and out while something works. Core
/// Animation runs the fade, so it costs islo. nothing per frame.
private struct PulsingSymbol: NSViewRepresentable {
    let symbol: String
    let color: NSColor
    let pointSize: CGFloat
    let pulses: Bool

    func makeNSView(context: Context) -> SymbolView { SymbolView() }

    func updateNSView(_ view: SymbolView, context: Context) {
        view.update(symbol: symbol, color: color, pointSize: pointSize, pulses: pulses)
    }

    final class SymbolView: NSView {
        private let symbolLayer = CALayer()
        private var pulses = false
        private var drawn = ""

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            symbolLayer.contentsGravity = .center
            layer?.addSublayer(symbolLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            symbolLayer.frame = bounds
            CATransaction.commit()
        }

        /// A window that comes back on screen has dropped its animations.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            symbolLayer.contentsScale = window?.backingScaleFactor ?? 2
            if window != nil { applyPulse() }
        }

        func update(symbol: String, color: NSColor, pointSize: CGFloat, pulses: Bool) {
            let key = "\(symbol)|\(color)|\(pointSize)"
            if key != drawn {
                drawn = key
                let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                symbolLayer.contentsScale = window?.backingScaleFactor ?? 2
                symbolLayer.contents = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(configuration)
                CATransaction.commit()
            }
            guard pulses != self.pulses else { return }
            self.pulses = pulses
            applyPulse()
        }

        private func applyPulse() {
            symbolLayer.removeAnimation(forKey: "pulse")
            guard pulses else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.5
            pulse.toValue = 1
            pulse.duration = 0.72
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            symbolLayer.add(pulse, forKey: "pulse")
        }
    }
}
