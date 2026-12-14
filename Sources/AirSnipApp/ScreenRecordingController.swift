import AppKit
import Carbon
import QuartzCore
import SwiftUI
import AirSnipCore

private final class LiveSelectionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class RecordingControlPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class RecordingBorderPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Zero-Accessibility-permission mouse click ripple highlighter inspired by QuickRecorder & Kap.
/// Intentionally NOT added to `ScreenCaptureKit` excluded windows so tutorial viewers see crisp click feedback.
@MainActor
private final class MouseClickHighlighter {
    private var panel: NSPanel?
    private var ringView: ClickRippleView?
    private var globalMonitor: Any?
    private var fadeTask: Task<Void, Never>?
    var avoidRectProvider: (() -> NSRect?)?

    var windowNumber: Int? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return num
    }

    func start() {
        guard globalMonitor == nil else { return }
        ensurePanel()
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            .rightMouseDown, .rightMouseDragged, .rightMouseUp
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] ev in
            Task { @MainActor [weak self] in
                self?.handleMouseEvent(ev)
            }
        }
    }

    func stop() {
        fadeTask?.cancel()
        fadeTask = nil
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let p = panel {
            p.ignoresMouseEvents = true
            p.isReleasedWhenClosed = false
            p.orderOut(nil)
            p.contentView = nil
            p.close()
        }
        panel = nil
        ringView = nil
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let side: CGFloat = 52
        let p = NSPanel(
            contentRect: NSRect(x: -200, y: -200, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.hidesOnDeactivate = false
        p.animationBehavior = .none
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let rv = ClickRippleView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        p.contentView = rv
        self.panel = p
        self.ringView = rv
    }

    private func handleMouseEvent(_ event: NSEvent) {
        let loc = NSEvent.mouseLocation
        if let avoid = avoidRectProvider?(), avoid.contains(loc) {
            return
        }
        ensurePanel()
        guard let panel, let ringView else { return }
        let side: CGFloat = 52
        let frame = NSRect(x: round(loc.x - side * 0.5), y: round(loc.y - side * 0.5), width: side, height: side)

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            fadeTask?.cancel()
            ringView.isRightClick = (event.type == .rightMouseDown)
            ringView.progress = 0.0
            ringView.isHeld = true
            ringView.needsDisplay = true
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()

        case .leftMouseDragged, .rightMouseDragged:
            if panel.isVisible {
                panel.setFrameOrigin(frame.origin)
            }

        case .leftMouseUp, .rightMouseUp:
            guard panel.isVisible else { return }
            panel.setFrameOrigin(frame.origin)
            ringView.isHeld = false
            fadeTask?.cancel()
            fadeTask = Task { @MainActor [weak self] in
                let steps = 8
                for i in 1...steps {
                    try? await Task.sleep(nanoseconds: 22_000_000)
                    guard !Task.isCancelled, let self, let p = self.panel, let rv = self.ringView else { return }
                    let t = CGFloat(i) / CGFloat(steps)
                    rv.progress = t
                    rv.needsDisplay = true
                    p.alphaValue = max(0, 1.0 - t)
                }
                self?.panel?.orderOut(nil)
            }

        default:
            break
        }
    }

    private final class ClickRippleView: NSView {
        var isRightClick: Bool = false
        var isHeld: Bool = false
        var progress: CGFloat = 0.0

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let cx = bounds.midX
            let cy = bounds.midY
            let baseRadius: CGFloat = isHeld ? 13.5 : (13.5 + progress * 9.5)
            let ringRect = CGRect(
                x: cx - baseRadius,
                y: cy - baseRadius,
                width: baseRadius * 2,
                height: baseRadius * 2
            )
            let strokeColor = isRightClick
                ? CGColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: 0.92)
                : CGColor(srgbRed: 0.94, green: 0.25, blue: 0.25, alpha: 0.92)
            let fillColor = isRightClick
                ? CGColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: isHeld ? 0.20 : 0.08)
                : CGColor(srgbRed: 0.94, green: 0.25, blue: 0.25, alpha: isHeld ? 0.20 : 0.08)

            ctx.setFillColor(fillColor)
            ctx.fillEllipse(in: ringRect)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85))
            ctx.setLineWidth(3.4)
            ctx.strokeEllipse(in: ringRect)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(2.2)
            ctx.strokeEllipse(in: ringRect)
        }
    }
}

@MainActor
public final class ScreenRecordingSessionController: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case selecting
        case countdown(Int)
        case starting
        case recording
        case paused
        case finalizing
        case stopped
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var recordingConfig: RecordingConfig
    @Published public private(set) var selectedScreen: NSScreen?
    @Published public private(set) var selectionTopDown: ASRect?
    @Published public private(set) var isFullScreenSelection: Bool = false
    @Published public private(set) var selectedWindowID: UInt32?
    @Published public private(set) var selectedWindowOwnerName: String?
    @Published public private(set) var outputPixelWidth: Int = 0
    @Published public private(set) var outputPixelHeight: Int = 0
    @Published public private(set) var elapsedSeconds: TimeInterval = 0
    @Published public private(set) var statusHint: String = ""

    public var appLanguage: AppLanguage
    private var theme: ThemeSetting

    private var selectionPanels: [(screen: NSScreen, panel: LiveSelectionOverlayPanel, view: LiveRecordingSelectionView)] = []
    private var setupBarWindow: RecordingControlPanel?
    private var borderWindow: RecordingBorderPanel?
    private var controlWindow: RecordingControlPanel?
    private let clickHighlighter = MouseClickHighlighter()

    private var engine: ScreenRecordingEngine?
    private var timerTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var activeSegmentStartUptime: TimeInterval?
    private var accumulatedElapsedSeconds: TimeInterval = 0

    public var onRecordingConfigChanged: ((RecordingConfig) -> Void)?
    public var onRecordingStateChanged: ((Phase, TimeInterval) -> Void)?
    public var onFinishRecording: ((ScreenRecordingOutcome, Bool) -> Void)?
    public var onCancel: (() -> Void)?

    public init(config: AirSnipConfig) {
        self.recordingConfig = config.recording
        self.appLanguage = config.language
        self.theme = config.theme
    }

    deinit {
        timerTask?.cancel()
        countdownTask?.cancel()
    }

    public var isActivelyRecordingOrPaused: Bool {
        switch phase {
        case .recording, .paused, .starting, .countdown:
            return true
        default:
            return false
        }
    }

    public var formattedTimer: String {
        RecordingVideoSpec.formatDuration(elapsedSeconds)
    }

    // MARK: - Entry Modes

    /// Interactive live framing mode (`⌃V` or Menu "屏幕录像"): allows dragging region, clicking isolated windows, or full screen,
    /// while configuring MP4/MOV/GIF, FPS, system audio, microphone, cursor & click highlights right on the floating Magpie bar.
    public func startInteractiveSelection() {
        guard phase == .idle else { return }
        guard ScreenCaptureService.hasScreenCapturePermission() else {
            _ = ScreenCaptureService.requestScreenCapturePermissionIfNeeded()
            ScreenCaptureService.showPermissionGuidanceAlert()
            phase = .stopped
            onCancel?()
            return
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            phase = .stopped
            onCancel?()
            return
        }

        phase = .selecting
        let primaryHeight = screens[0].frame.height
        let globalWindows = ScreenCaptureService.queryOnScreenWindowsGlobalTopDown()
        let mouseGlobal = NSEvent.mouseLocation
        var initialScreen = screens[0]

        for screen in screens {
            if screen.frame.contains(mouseGlobal) {
                initialScreen = screen
            }
            let topDownY = primaryHeight - screen.frame.maxY
            let screenTopDown = ASRect(
                x: Double(screen.frame.minX),
                y: Double(topDownY),
                width: Double(screen.frame.width),
                height: Double(screen.frame.height)
            )
            let localScreenSize = ASRect(x: 0, y: 0, width: screenTopDown.width, height: screenTopDown.height)
            let localWindows: [WindowSnapCandidate] = globalWindows.compactMap { desc in
                let wr = desc.globalRectTopDown
                let ix0 = max(screenTopDown.minX, wr.minX)
                let iy0 = max(screenTopDown.minY, wr.minY)
                let ix1 = min(screenTopDown.maxX, wr.maxX)
                let iy1 = min(screenTopDown.maxY, wr.maxY)
                let localRect = ASRect(
                    x: ix0 - screenTopDown.minX,
                    y: iy0 - screenTopDown.minY,
                    width: ix1 - ix0,
                    height: iy1 - iy0
                )
                let unclipped = ASRect(
                    x: wr.minX - screenTopDown.minX,
                    y: wr.minY - screenTopDown.minY,
                    width: wr.width,
                    height: wr.height
                )
                return WindowSnapCandidate.make(
                    windowID: desc.windowID,
                    localRect: localRect,
                    unclippedLocalRect: unclipped,
                    ownerName: desc.ownerName,
                    title: desc.title,
                    screenSize: localScreenSize
                )
            }

            let panel = LiveSelectionOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.animationBehavior = .none
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.acceptsMouseMovedEvents = true
            panel.setFrame(screen.frame, display: false)

            let view = LiveRecordingSelectionView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screen: screen,
                windowCandidates: localWindows,
                windowSnapEnabled: true,
                controller: self
            )
            panel.contentView = view
            panel.orderFrontRegardless()
            selectionPanels.append((screen: screen, panel: panel, view: view))
        }

        selectedScreen = initialScreen
        refreshOutputDimensions()
        setupPreRecordBarWindow(on: initialScreen)

        if let targetEntry = selectionPanels.first(where: { $0.screen == initialScreen }) ?? selectionPanels.first {
            targetEntry.panel.makeKeyAndOrderFront(nil)
            targetEntry.panel.makeFirstResponder(targetEntry.view)
        }
        onRecordingStateChanged?(phase, 0)
    }

    /// Direct start from Screenshot selection toolbar (`⌃A` / `⌃S` → select area or isolated window → click Record or press `V`).
    public func startImmediateRecording(screen: NSScreen, regionTopDown: ASRect, windowID: UInt32? = nil) {
        guard phase == .idle else { return }
        guard ScreenCaptureService.hasScreenCapturePermission() else {
            _ = ScreenCaptureService.requestScreenCapturePermissionIfNeeded()
            ScreenCaptureService.showPermissionGuidanceAlert()
            phase = .stopped
            onCancel?()
            return
        }
        let fullRect = ASRect(x: 0, y: 0, width: Double(screen.frame.width), height: Double(screen.frame.height))
        let clamped = regionTopDown.clampedToBounds(width: fullRect.width, height: fullRect.height)
        guard clamped.width >= 16 && clamped.height >= 16 else {
            ToastHUD.show(L10n.tr("录制区域过小", "Recording area too small", in: appLanguage))
            phase = .stopped
            onCancel?()
            return
        }
        selectedScreen = screen
        selectionTopDown = clamped
        selectedWindowID = (windowID ?? 0) != 0 ? windowID : nil
        selectedWindowOwnerName = nil
        isFullScreenSelection = (selectedWindowID == nil)
            && (abs(clamped.width - fullRect.width) < 2.0 && abs(clamped.height - fullRect.height) < 2.0)
        refreshOutputDimensions()
        beginLiveRecording(skipCountdown: true)
    }

    // MARK: - Pre-Record Configuration & Selection Mutations

    public func updateSelection(
        on screen: NSScreen,
        rect: ASRect?,
        isFullScreen: Bool = false,
        windowCandidate: WindowSnapCandidate? = nil
    ) {
        selectedScreen = screen
        selectionTopDown = rect
        isFullScreenSelection = isFullScreen
        if let cand = windowCandidate, cand.windowID != 0 {
            selectedWindowID = cand.windowID
            selectedWindowOwnerName = cand.ownerName
        } else {
            selectedWindowID = nil
            selectedWindowOwnerName = nil
        }
        for entry in selectionPanels where entry.screen != screen {
            entry.view.clearSelectionSilently()
        }
        for entry in selectionPanels where entry.screen == screen {
            entry.view.syncSelectionFromController(rect)
        }
        refreshOutputDimensions()
        repositionSetupBarWindow()
    }

    public func selectFullScreen() {
        let targetScreen = selectedScreen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        let full = ASRect(x: 0, y: 0, width: Double(screen.frame.width), height: Double(screen.frame.height))
        updateSelection(on: screen, rect: full, isFullScreen: true, windowCandidate: nil)
    }

    public func setFormat(_ format: RecordingFormat) {
        guard recordingConfig.format != format else { return }
        recordingConfig.format = format
        onRecordingConfigChanged?(recordingConfig)
        repositionSetupBarWindow()
    }

    public func toggleFrameRate() {
        recordingConfig.frameRate = (recordingConfig.frameRate == .fps30) ? .fps60 : .fps30
        onRecordingConfigChanged?(recordingConfig)
    }

    public func toggleSystemAudio() {
        guard recordingConfig.format.supportsAudio else { return }
        recordingConfig.captureSystemAudio.toggle()
        onRecordingConfigChanged?(recordingConfig)
    }

    public func toggleMicrophone() {
        guard recordingConfig.format.supportsAudio else { return }
        recordingConfig.captureMicrophone.toggle()
        onRecordingConfigChanged?(recordingConfig)
    }

    public func toggleShowCursor() {
        recordingConfig.showCursor.toggle()
        onRecordingConfigChanged?(recordingConfig)
    }

    public func toggleHighlightClicks() {
        recordingConfig.highlightClicks.toggle()
        onRecordingConfigChanged?(recordingConfig)
    }

    private func refreshOutputDimensions() {
        let screen = selectedScreen ?? NSScreen.main ?? NSScreen.screens.first
        let scale = max(1.0, Double(screen?.backingScaleFactor ?? 2.0))
        let rect = selectionTopDown ?? ASRect(
            x: 0,
            y: 0,
            width: Double(screen?.frame.width ?? 1440),
            height: Double(screen?.frame.height ?? 900)
        )
        let dims = RecordingVideoSpec.evenPixelDimensions(
            pointWidth: rect.width,
            pointHeight: rect.height,
            scale: scale,
            maxLongEdge: 3840
        )
        outputPixelWidth = dims.width
        outputPixelHeight = dims.height
    }

    private var desiredSetupBarWidth: CGFloat {
        appLanguage.isEnglish ? 684 : 644
    }

    private func setupPreRecordBarWindow(on screen: NSScreen) {
        let vis = screen.visibleFrame
        let barW = min(vis.width - 20, desiredSetupBarWidth)
        let barH: CGFloat = 42
        let barX = round(vis.midX - barW * 0.5)
        let barY = vis.minY + 34

        let win = RecordingControlPanel(
            contentRect: NSRect(x: barX, y: barY, width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.hidesOnDeactivate = false
        win.animationBehavior = .none
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        applyWindowTheme(to: win)
        win.contentView = FirstMouseHostingView(rootView: RecordingSetupBarView(controller: self))
        win.orderFrontRegardless()
        self.setupBarWindow = win
        repositionSetupBarWindow()
    }

    fileprivate func repositionSetupBarWindow() {
        guard let win = setupBarWindow else { return }
        let screen = selectedScreen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let sFrame = screen.frame
        let vis = screen.visibleFrame
        let barW = min(vis.width - 20, desiredSetupBarWidth)
        let barH: CGFloat = 42

        let barX: CGFloat
        let barY: CGFloat
        if let sel = selectionTopDown, !isFullScreenSelection {
            let vpAppKit = NSRect(
                x: sFrame.minX + CGFloat(sel.minX),
                y: sFrame.maxY - CGFloat(sel.maxY),
                width: CGFloat(sel.width),
                height: CGFloat(sel.height)
            )
            barX = round(max(vis.minX + 10, min(vis.maxX - barW - 10, vpAppKit.midX - barW * 0.5)))
            if vpAppKit.minY - barH - 10 >= vis.minY + 8 {
                barY = round(vpAppKit.minY - barH - 10)
            } else if vpAppKit.maxY + 10 + barH <= vis.maxY - 8 {
                barY = round(vpAppKit.maxY + 10)
            } else {
                barY = round(max(vis.minY + 16, vpAppKit.minY + 14))
            }
        } else {
            barX = round(vis.midX - barW * 0.5)
            barY = round(vis.minY + 34)
        }
        win.setFrame(NSRect(x: barX, y: barY, width: barW, height: barH), display: true)
    }

    private func teardownSelectionWindows() {
        for entry in selectionPanels {
            entry.panel.ignoresMouseEvents = true
            entry.panel.isReleasedWhenClosed = false
            entry.panel.orderOut(nil)
            entry.panel.contentView = nil
            entry.panel.close()
        }
        selectionPanels.removeAll()

        if let setupWin = setupBarWindow {
            setupWin.ignoresMouseEvents = true
            setupWin.isReleasedWhenClosed = false
            setupWin.orderOut(nil)
            setupWin.contentView = nil
            setupWin.close()
            setupBarWindow = nil
        }
        NSCursor.arrow.set()
    }

    // MARK: - Live Recording Lifecycle

    public func beginLiveRecording(skipCountdown: Bool = false) {
        guard phase == .selecting || phase == .idle else { return }
        let targetScreen = selectedScreen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen = targetScreen else {
            cancel()
            return
        }

        let fullRect = ASRect(x: 0, y: 0, width: Double(screen.frame.width), height: Double(screen.frame.height))
        let region: ASRect
        let fullScreen: Bool
        let targetWinID = selectedWindowID

        if let sel = selectionTopDown, sel.width >= 16 && sel.height >= 16 {
            region = sel.clampedToBounds(width: fullRect.width, height: fullRect.height)
            fullScreen = (targetWinID == nil) && (isFullScreenSelection
                || (abs(region.width - fullRect.width) < 2.0 && abs(region.height - fullRect.height) < 2.0))
        } else {
            region = fullRect
            fullScreen = true
        }

        selectedScreen = screen
        selectionTopDown = region
        isFullScreenSelection = fullScreen
        refreshOutputDimensions()

        // Close interactive selection overlay in 0ms so desktop receives normal input immediately
        teardownSelectionWindows()
        statusHint = ""

        setupLiveRecordingWindows(
            screen: screen,
            viewportTopDown: region,
            isFullScreen: fullScreen,
            isIsolatedWindow: targetWinID != nil
        )

        let countdownSecs = skipCountdown ? 0 : recordingConfig.countdown.rawValue
        if countdownSecs > 0 {
            phase = .countdown(countdownSecs)
            onRecordingStateChanged?(phase, 0)
            countdownTask?.cancel()
            countdownTask = Task { @MainActor [weak self] in
                for remaining in stride(from: countdownSecs, through: 1, by: -1) {
                    guard !Task.isCancelled, let self, case .countdown = self.phase else { return }
                    self.phase = .countdown(remaining)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard !Task.isCancelled, let self, case .countdown = self.phase else { return }
                self.launchCaptureEngine(screen: screen, region: region, fullScreen: fullScreen, windowID: targetWinID)
            }
        } else {
            launchCaptureEngine(screen: screen, region: region, fullScreen: fullScreen, windowID: targetWinID)
        }
    }

    private func launchCaptureEngine(
        screen: NSScreen,
        region: ASRect,
        fullScreen: Bool,
        windowID: UInt32?
    ) {
        phase = .starting
        if recordingConfig.highlightClicks {
            clickHighlighter.avoidRectProvider = { [weak self] in
                self?.controlWindow?.frame
            }
            clickHighlighter.start()
        }

        let excludedIDs = currentOwnWindowIDsExcludingClickHighlight()
        let target = ScreenRecordingTarget(
            screen: screen,
            regionTopDown: region,
            isFullScreen: fullScreen,
            windowID: windowID
        )
        let cfgSnapshot = recordingConfig

        Task { @MainActor [weak self] in
            guard let self, self.phase == .starting else { return }
            do {
                let recEngine = try await ScreenRecordingEngine(
                    target: target,
                    recordingConfig: cfgSnapshot,
                    excludingWindowNumbers: excludedIDs
                )
                guard self.phase == .starting else {
                    await recEngine.cancel()
                    return
                }
                recEngine.onStreamStoppedUnexpectedly = { [weak self] _ in
                    guard let self, (self.phase == .recording || self.phase == .paused) else { return }
                    self.finishAndSave(forceDialog: false)
                }
                self.outputPixelWidth = recEngine.pixelWidth
                self.outputPixelHeight = recEngine.pixelHeight
                if let notice = recEngine.microphoneFallbackNotice {
                    self.statusHint = notice
                }
                try await recEngine.start()
                await recEngine.updateExcludedWindows(self.currentOwnWindowIDsExcludingClickHighlight(), target: target)
                guard self.phase == .starting else {
                    await recEngine.cancel()
                    return
                }
                self.engine = recEngine
                self.accumulatedElapsedSeconds = 0
                self.elapsedSeconds = 0
                self.activeSegmentStartUptime = ProcessInfo.processInfo.systemUptime
                self.phase = .recording
                self.startTimerLoop()
                self.onRecordingStateChanged?(.recording, 0)
            } catch {
                self.clickHighlighter.stop()
                self.teardownLiveRecordingWindows()
                self.phase = .stopped
                self.onRecordingStateChanged?(.stopped, 0)
                ToastHUD.show(
                    error.localizedDescription,
                    symbol: "exclamationmark.triangle.fill",
                    tint: .systemOrange,
                    duration: 3.0
                )
                self.onCancel?()
            }
        }
    }

    public func togglePause() {
        switch phase {
        case .recording:
            engine?.setPaused(true)
            clickHighlighter.stop()
            if let segStart = activeSegmentStartUptime {
                accumulatedElapsedSeconds += max(0, ProcessInfo.processInfo.systemUptime - segStart)
            }
            activeSegmentStartUptime = nil
            elapsedSeconds = accumulatedElapsedSeconds
            phase = .paused
            onRecordingStateChanged?(.paused, elapsedSeconds)
        case .paused:
            engine?.setPaused(false)
            if recordingConfig.highlightClicks {
                clickHighlighter.start()
            }
            activeSegmentStartUptime = ProcessInfo.processInfo.systemUptime
            phase = .recording
            onRecordingStateChanged?(.recording, elapsedSeconds)
        default:
            break
        }
    }

    public func finishAndSave(forceDialog: Bool = false) {
        switch phase {
        case .recording, .paused:
            break
        case .starting, .countdown:
            cancel()
            return
        default:
            return
        }

        timerTask?.cancel()
        timerTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        clickHighlighter.stop()

        if let segStart = activeSegmentStartUptime {
            accumulatedElapsedSeconds += max(0, ProcessInfo.processInfo.systemUptime - segStart)
            activeSegmentStartUptime = nil
        }
        elapsedSeconds = accumulatedElapsedSeconds
        phase = .finalizing
        statusHint = (recordingConfig.format == .gif)
            ? L10n.tr("正在生成 GIF…", "Encoding GIF…", in: appLanguage)
            : L10n.tr("正在封装视频…", "Finalizing…", in: appLanguage)
        onRecordingStateChanged?(.finalizing, elapsedSeconds)

        if let bWin = borderWindow {
            bWin.ignoresMouseEvents = true
            bWin.isReleasedWhenClosed = false
            bWin.orderOut(nil)
            bWin.contentView = nil
            bWin.close()
            borderWindow = nil
        }
        if recordingConfig.format != .gif {
            teardownLiveRecordingWindows()
        }

        guard let activeEngine = engine else {
            teardownLiveRecordingWindows()
            phase = .stopped
            onRecordingStateChanged?(.stopped, 0)
            onCancel?()
            return
        }
        engine = nil

        Task { @MainActor [weak self] in
            guard let self else {
                _ = try? await activeEngine.stop()
                return
            }
            do {
                let outcome = try await activeEngine.stop()
                self.teardownLiveRecordingWindows()
                self.phase = .stopped
                self.onRecordingStateChanged?(.stopped, 0)
                self.onFinishRecording?(outcome, forceDialog)
            } catch {
                self.teardownLiveRecordingWindows()
                self.phase = .stopped
                self.onRecordingStateChanged?(.stopped, 0)
                ToastHUD.show(
                    error.localizedDescription,
                    symbol: "exclamationmark.triangle.fill",
                    tint: .systemOrange,
                    duration: 3.0
                )
                self.onCancel?()
            }
        }
    }

    public func cancel() {
        guard phase != .stopped && phase != .finalizing else { return }
        timerTask?.cancel()
        timerTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        clickHighlighter.stop()
        activeSegmentStartUptime = nil
        let activeEngine = engine
        engine = nil
        teardownSelectionWindows()
        teardownLiveRecordingWindows()
        phase = .stopped
        onRecordingStateChanged?(.stopped, 0)
        if let activeEngine {
            Task {
                await activeEngine.cancel()
            }
        }
        onCancel?()
    }

    private func startTimerLoop() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { break }
                if self.phase == .recording, let segStart = self.activeSegmentStartUptime {
                    let total = self.accumulatedElapsedSeconds + max(0, ProcessInfo.processInfo.systemUptime - segStart)
                    let prevWhole = Int(self.elapsedSeconds)
                    self.elapsedSeconds = total
                    if Int(total) != prevWhole {
                        self.onRecordingStateChanged?(.recording, total)
                    }
                }
            }
        }
    }

    private func currentOwnWindowIDsExcludingClickHighlight() -> Set<Int> {
        let clickWinID = clickHighlighter.windowNumber
        var ids = Set<Int>()
        for window in NSApp.windows {
            let num = window.windowNumber
            if num > 0 && num != clickWinID {
                ids.insert(num)
            }
        }
        if let id = borderWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = controlWindow?.windowNumber, id > 0 { ids.insert(id) }
        return ids
    }

    private func setupLiveRecordingWindows(
        screen: NSScreen,
        viewportTopDown: ASRect,
        isFullScreen: Bool,
        isIsolatedWindow: Bool
    ) {
        let sFrame = screen.frame
        let vpAppKit = NSRect(
            x: sFrame.minX + CGFloat(viewportTopDown.minX),
            y: sFrame.maxY - CGFloat(viewportTopDown.maxY),
            width: CGFloat(viewportTopDown.width),
            height: CGFloat(viewportTopDown.height)
        )

        // Show stationary viewport guide border only for fixed custom screen regions
        if !isFullScreen && !isIsolatedWindow {
            let bWin = RecordingBorderPanel(
                contentRect: sFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            bWin.hidesOnDeactivate = false
            bWin.animationBehavior = .none
            bWin.setFrame(sFrame, display: false)
            bWin.isOpaque = false
            bWin.backgroundColor = .clear
            bWin.level = .statusBar
            bWin.ignoresMouseEvents = true
            bWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            bWin.contentView = RecordingLiveBorderOverlayView(
                frame: NSRect(origin: .zero, size: sFrame.size),
                viewportInView: NSRect(
                    x: vpAppKit.minX - sFrame.minX,
                    y: vpAppKit.minY - sFrame.minY,
                    width: vpAppKit.width,
                    height: vpAppKit.height
                ),
                controller: self
            )
            bWin.orderFrontRegardless()
            self.borderWindow = bWin
        }

        let vis = screen.visibleFrame
        let isEn = appLanguage.isEnglish
        let barW: CGFloat = isEn ? 396 : 366
        let barH: CGFloat = 40
        let barX: CGFloat
        let barY: CGFloat
        if isFullScreen {
            barX = round(vis.maxX - barW - 20)
            barY = round(vis.minY + 20)
        } else {
            barX = round(max(vis.minX + 12, min(vis.maxX - barW - 12, vpAppKit.midX - barW * 0.5)))
            if vpAppKit.minY - barH - 10 >= vis.minY + 8 {
                barY = round(vpAppKit.minY - barH - 10)
            } else if vpAppKit.maxY + 10 + barH <= vis.maxY - 8 {
                barY = round(vpAppKit.maxY + 10)
            } else {
                barY = round(max(vis.minY + 16, vpAppKit.minY + 14))
            }
        }

        let cWin = RecordingControlPanel(
            contentRect: NSRect(x: barX, y: barY, width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cWin.hidesOnDeactivate = false
        cWin.animationBehavior = .none
        cWin.isOpaque = false
        cWin.backgroundColor = .clear
        cWin.hasShadow = true
        cWin.isMovableByWindowBackground = true
        cWin.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        cWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        applyWindowTheme(to: cWin)
        cWin.contentView = FirstMouseHostingView(rootView: RecordingActiveControlBarView(controller: self))
        cWin.orderFrontRegardless()
        self.controlWindow = cWin
    }

    private func teardownLiveRecordingWindows() {
        for win in [borderWindow, controlWindow].compactMap({ $0 }) {
            win.ignoresMouseEvents = true
            win.isReleasedWhenClosed = false
            win.orderOut(nil)
            win.contentView = nil
            win.close()
        }
        borderWindow = nil
        controlWindow = nil
    }

    private func applyWindowTheme(to win: NSWindow) {
        switch theme {
        case .follow: win.appearance = nil
        case .light: win.appearance = NSAppearance(named: .aqua)
        case .dark: win.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - Live Pre-Record Framing View (Top-Down Flipped Coordinates)

@MainActor
private final class LiveRecordingSelectionView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private let targetScreen: NSScreen
    private let windowCandidates: [WindowSnapCandidate]
    private let windowSnapEnabled: Bool
    private weak var controller: ScreenRecordingSessionController?

    private enum DragState {
        case none
        case creating(origin: ASPoint, moved: Bool)
        case moving(startMouse: ASPoint, initialRect: ASRect)
        case resizing(handle: ResizeHandle, initialRect: ASRect)
    }

    private var selection: ASRect?
    private var hoveredWindow: WindowSnapCandidate?
    private var windowPickerMode: Bool = false
    private var windowDepthIndex: Int = 0
    private var cursorPoint: ASPoint = ASPoint(200, 200)
    private var dragState: DragState = .none

    init(
        frame: NSRect,
        screen: NSScreen,
        windowCandidates: [WindowSnapCandidate],
        windowSnapEnabled: Bool,
        controller: ScreenRecordingSessionController
    ) {
        self.targetScreen = screen
        self.windowCandidates = windowCandidates
        self.windowSnapEnabled = windowSnapEnabled
        self.controller = controller
        super.init(frame: frame)

        let globalMouse = NSEvent.mouseLocation
        let sf = screen.frame
        if sf.contains(globalMouse) {
            let initPt = ASPoint(Double(globalMouse.x - sf.minX), Double(sf.maxY - globalMouse.y))
            self.cursorPoint = initPt
            self.hoveredWindow = resolveHoveredWindow(at: initPt)
        }

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) { nil }

    func clearSelectionSilently() {
        selection = nil
        needsDisplay = true
    }

    func syncSelectionFromController(_ rect: ASRect?) {
        selection = rect
        if rect != nil {
            hoveredWindow = nil
        }
        needsDisplay = true
    }

    private func resolveHoveredWindow(at pt: ASPoint) -> WindowSnapCandidate? {
        guard windowPickerMode || windowSnapEnabled else { return nil }
        return WindowSnapResolver.resolveCandidate(
            at: pt,
            candidatesFrontToBack: windowCandidates,
            allowMaximizedSnap: true,
            depthIndex: windowDepthIndex
        )
    }

    private func hitResizeHandle(at pt: ASPoint, in rect: ASRect) -> ResizeHandle? {
        for h in ResizeHandle.allCases {
            if pt.distance(to: h.position(in: rect)) <= 9.0 {
                return h
            }
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let activeRect = selection ?? hoveredWindow?.rect

        ctx.saveGState()
        if let r = activeRect {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(r.cgRect)
            ctx.addPath(path)
            ctx.clip(using: .evenOdd)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.32))
            ctx.fill(bounds)
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22))
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        guard let r = activeRect else { return }
        let cgR = r.cgRect

        ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
        ctx.setLineWidth(2.0)
        ctx.stroke(cgR.insetBy(dx: -1.5, dy: -1.5))

        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
        ctx.setLineWidth(1.5)
        ctx.stroke(cgR.insetBy(dx: -0.5, dy: -0.5))

        if let sel = selection {
            for h in ResizeHandle.allCases {
                let p = h.position(in: sel).cgPoint
                let handleRect = CGRect(x: p.x - 4.2, y: p.y - 4.2, width: 8.4, height: 8.4)
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: handleRect)
                ctx.setStrokeColor(CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 0.92))
                ctx.setLineWidth(1.4)
                ctx.strokeEllipse(in: handleRect)
            }
        }

        let scale = Double(targetScreen.backingScaleFactor)
        let dims = RecordingVideoSpec.evenPixelDimensions(pointWidth: r.width, pointHeight: r.height, scale: scale)
        let badgeText: String
        if let lockedWinName = controller?.selectedWindowOwnerName,
           !lockedWinName.isEmpty,
           controller?.selectedWindowID != nil {
            badgeText = "\(lockedWinName) · \(dims.width) × \(dims.height)"
        } else if selection == nil, let hw = hoveredWindow, !hw.ownerName.isEmpty {
            badgeText = "\(hw.ownerName) · \(dims.width) × \(dims.height)"
        } else {
            badgeText = "\(dims.width) × \(dims.height)"
        }
        drawDimensionsPill(in: ctx, text: badgeText, aboveRect: cgR)
    }

    private func drawDimensionsPill(in ctx: CGContext, text: String, aboveRect rect: CGRect) {
        let font = OverlayCanvasView.magnifierFont
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let padX: CGFloat = 8
        let pillW = ceil(textSize.width + padX * 2 + 12)
        let pillH: CGFloat = 22
        let pillX = max(8, min(bounds.width - pillW - 8, rect.minX))
        let pillY = (rect.minY - pillH - 6 >= 6) ? (rect.minY - pillH - 6) : (rect.minY + 6)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        ctx.saveGState()
        let path = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 0.88))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        ctx.setFillColor(CGColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0))
        ctx.fillEllipse(in: CGRect(x: pillRect.minX + 8, y: pillRect.midY - 3, width: 6, height: 6))
        ctx.restoreGState()

        nsText.draw(
            at: NSPoint(x: pillRect.minX + 19, y: round(pillRect.midY - textSize.height * 0.5)),
            withAttributes: attrs
        )
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = ASPoint(convert(event.locationInWindow, from: nil))
        cursorPoint = pt
        if selection == nil {
            let nextHover = resolveHoveredWindow(at: pt)
            if nextHover != hoveredWindow {
                hoveredWindow = nextHover
                needsDisplay = true
            }
        }
        updateCursor(at: pt)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        let pt = ASPoint(convert(event.locationInWindow, from: nil))
        cursorPoint = pt

        if let sel = selection {
            if event.clickCount == 2 && sel.contains(pt) {
                controller?.beginLiveRecording()
                return
            }
            if let h = hitResizeHandle(at: pt, in: sel) {
                dragState = .resizing(handle: h, initialRect: sel)
                return
            }
            if sel.contains(pt) {
                dragState = .moving(startMouse: pt, initialRect: sel)
                NSCursor.closedHand.set()
                return
            }
        }
        dragState = .creating(origin: pt, moved: false)
    }

    override func mouseDragged(with event: NSEvent) {
        let raw = ASPoint(convert(event.locationInWindow, from: nil))
        let pt = ASPoint(
            max(0, min(Double(bounds.width), raw.x)),
            max(0, min(Double(bounds.height), raw.y))
        )
        cursorPoint = pt

        switch dragState {
        case .none:
            break
        case .creating(let origin, _):
            let moved = origin.distance(to: pt) >= 4.0
            dragState = .creating(origin: origin, moved: moved)
            if moved {
                hoveredWindow = nil
                let rect = ASRect.between(origin, pt)
                selection = rect
                controller?.updateSelection(on: targetScreen, rect: rect, isFullScreen: false, windowCandidate: nil)
                needsDisplay = true
            }
        case .moving(let startMouse, let initial):
            let dx = pt.x - startMouse.x
            let dy = pt.y - startMouse.y
            let nx = max(0, min(Double(bounds.width) - initial.width, initial.x + dx))
            let ny = max(0, min(Double(bounds.height) - initial.height, initial.y + dy))
            let rect = ASRect(x: nx, y: ny, width: initial.width, height: initial.height)
            selection = rect
            controller?.updateSelection(on: targetScreen, rect: rect, isFullScreen: false, windowCandidate: nil)
            needsDisplay = true
        case .resizing(let handle, let initial):
            let rect = resizedRect(initial: initial, handle: handle, to: pt)
                .clampedToBounds(width: Double(bounds.width), height: Double(bounds.height))
            if rect.width >= 16 && rect.height >= 16 {
                selection = rect
                controller?.updateSelection(on: targetScreen, rect: rect, isFullScreen: false, windowCandidate: nil)
                needsDisplay = true
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = ASPoint(convert(event.locationInWindow, from: nil))
        switch dragState {
        case .creating(_, let moved):
            if !moved {
                if let cand = hoveredWindow ?? resolveHoveredWindow(at: pt) {
                    selection = cand.rect
                    hoveredWindow = nil
                    controller?.updateSelection(on: targetScreen, rect: cand.rect, isFullScreen: false, windowCandidate: cand)
                    needsDisplay = true
                }
            } else if let sel = selection, (sel.width < 16 || sel.height < 16) {
                selection = nil
                hoveredWindow = resolveHoveredWindow(at: pt)
                controller?.updateSelection(on: targetScreen, rect: nil, isFullScreen: false, windowCandidate: nil)
                needsDisplay = true
            }
        default:
            break
        }
        dragState = .none
        updateCursor(at: pt)
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.cancel()
    }

    override func keyDown(with event: NSEvent) {
        let kc = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shift = flags.contains(.shift)
        let opt = flags.contains(.option)

        switch kc {
        case kVK_Escape:
            controller?.cancel()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            controller?.beginLiveRecording()
        case kVK_Space:
            if selection == nil && !event.isARepeat {
                windowPickerMode.toggle()
                windowDepthIndex = 0
                hoveredWindow = resolveHoveredWindow(at: cursorPoint)
                needsDisplay = true
            }
        case kVK_Tab where selection == nil:
            let hits = WindowSnapResolver.candidatesContaining(
                at: cursorPoint,
                candidatesFrontToBack: windowCandidates,
                allowMaximizedSnap: true
            )
            if hits.count > 1 {
                windowDepthIndex += shift ? -1 : 1
                hoveredWindow = resolveHoveredWindow(at: cursorPoint)
                needsDisplay = true
            }
        case kVK_Delete, kVK_ForwardDelete:
            if selection != nil {
                selection = nil
                hoveredWindow = resolveHoveredWindow(at: cursorPoint)
                controller?.updateSelection(on: targetScreen, rect: nil, isFullScreen: false, windowCandidate: nil)
                needsDisplay = true
            }
        case kVK_ANSI_A where flags.contains(.command):
            controller?.selectFullScreen()
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            guard var sel = selection else { return }
            let step = shift ? 5.0 : 1.0
            if opt {
                if kc == kVK_LeftArrow  { sel.width = max(16, sel.width - step) }
                if kc == kVK_RightArrow { sel.width = min(Double(bounds.width) - sel.x, sel.width + step) }
                if kc == kVK_UpArrow    { sel.height = max(16, sel.height - step) }
                if kc == kVK_DownArrow  { sel.height = min(Double(bounds.height) - sel.y, sel.height + step) }
            } else {
                if kc == kVK_LeftArrow  { sel.x = max(0, sel.x - step) }
                if kc == kVK_RightArrow { sel.x = min(Double(bounds.width) - sel.width, sel.x + step) }
                if kc == kVK_UpArrow    { sel.y = max(0, sel.y - step) }
                if kc == kVK_DownArrow  { sel.y = min(Double(bounds.height) - sel.height, sel.y + step) }
            }
            selection = sel
            controller?.updateSelection(on: targetScreen, rect: sel, isFullScreen: false, windowCandidate: nil)
            needsDisplay = true
        default:
            break
        }
    }

    private func updateCursor(at pt: ASPoint) {
        guard window?.isVisible == true else { return }
        if let sel = selection {
            if let h = hitResizeHandle(at: pt, in: sel) {
                DirectionalResizeCursor.cursor(for: h).set()
                return
            }
            if sel.contains(pt) {
                NSCursor.openHand.set()
                return
            }
        } else if hoveredWindow != nil {
            NSCursor.pointingHand.set()
            return
        }
        NSCursor.crosshair.set()
    }

    private func resizedRect(initial: ASRect, handle: ResizeHandle, to pt: ASPoint) -> ASRect {
        var x0 = initial.minX
        var y0 = initial.minY
        var x1 = initial.maxX
        var y1 = initial.maxY
        switch handle {
        case .topLeft:     x0 = pt.x; y0 = pt.y
        case .top:         y0 = pt.y
        case .topRight:    x1 = pt.x; y0 = pt.y
        case .right:       x1 = pt.x
        case .bottomRight: x1 = pt.x; y1 = pt.y
        case .bottom:      y1 = pt.y
        case .bottomLeft:  x0 = pt.x; y1 = pt.y
        case .left:        x0 = pt.x
        }
        return ASRect.between(ASPoint(x0, y0), ASPoint(x1, y1))
    }
}

// MARK: - Live Click-Through Viewport Border (Excluded from SCStream)

private final class RecordingLiveBorderOverlayView: NSView {
    let viewportInView: NSRect
    weak var controller: ScreenRecordingSessionController?

    init(frame: NSRect, viewportInView: NSRect, controller: ScreenRecordingSessionController) {
        self.viewportInView = viewportInView
        self.controller = controller
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let outerRim = viewportInView.insetBy(dx: -2.25, dy: -2.25)
        ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
        ctx.setLineWidth(2.2)
        ctx.stroke(outerRim)

        let innerRim = viewportInView.insetBy(dx: -1.0, dy: -1.0)
        ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.26, blue: 0.26, alpha: 0.94))
        ctx.setLineWidth(1.5)
        ctx.stroke(innerRim)
    }
}

// MARK: - Magpie Floating Pill Button Style for Recording Bars

private struct RecordingBarPillStyle: ButtonStyle {
    enum Role {
        case secondary
        case activeThumb
        case recordPrimary
        case stopPrimary
    }

    var role: Role = .secondary
    var compact: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        InnerPill(configuration: configuration, role: role, compact: compact, isEnabled: isEnabled)
    }

    private struct InnerPill: View {
        @Environment(\.colorScheme) private var colorScheme
        let configuration: Configuration
        let role: Role
        let compact: Bool
        let isEnabled: Bool
        @State private var isHovered = false

        var body: some View {
            let p = MagpiePalette(colorScheme: colorScheme)
            let recordRed = Color(.sRGB, red: 0.92, green: 0.22, blue: 0.22, opacity: 1.0)
            let bg: Color = {
                switch role {
                case .recordPrimary:
                    return recordRed.opacity(configuration.isPressed ? 0.82 : (isHovered ? 0.91 : 1.0))
                case .stopPrimary:
                    return p.solidBtnBg.opacity(configuration.isPressed ? 0.82 : (isHovered ? 0.90 : 1.0))
                case .activeThumb:
                    return p.segmentedThumb
                case .secondary:
                    return isHovered ? p.navActivePill : p.segmentedTrack
                }
            }()
            let fg: Color = {
                switch role {
                case .recordPrimary:
                    return .white
                case .stopPrimary:
                    return p.solidBtnFg
                case .activeThumb:
                    return p.inkPrimary
                case .secondary:
                    return p.inkSecondary
                }
            }()

            configuration.label
                .font(.system(size: 11.5, weight: (role == .secondary) ? .medium : .semibold))
                .foregroundStyle(fg)
                .padding(.horizontal, compact ? 7.0 : 9.0)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(bg)
                )
                .overlay {
                    if role == .activeThumb {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(p.segmentedThumbBorder, lineWidth: 0.85)
                    }
                }
                .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
                .opacity(isEnabled ? 1.0 : 0.38)
                .onHover { isHovered = $0 }
        }
    }
}

// MARK: - 1. Pre-Record Setup Bar (`RecordingSetupBarView`)

struct RecordingSetupBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: ScreenRecordingSessionController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage
        let cfg = controller.recordingConfig
        let hasAudioFormat = cfg.format.supportsAudio

        HStack(spacing: 5) {
            HStack(spacing: 5) {
                if controller.selectedWindowID != nil {
                    Image(systemName: "macwindow")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(p.inkPrimary)
                } else {
                    Circle()
                        .fill(Color(.sRGB, red: 0.93, green: 0.25, blue: 0.25, opacity: 1.0))
                        .frame(width: 6.5, height: 6.5)
                }

                if controller.selectionTopDown != nil {
                    Text("\(controller.outputPixelWidth) × \(controller.outputPixelHeight)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(p.inkMono)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(L10n.tr("框选或点选窗口", "Drag or Click Window", in: l))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(p.inkSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            Spacer(minLength: 4)

            Button(L10n.tr("全屏", "Full", in: l)) {
                controller.selectFullScreen()
            }
            .buttonStyle(RecordingBarPillStyle(role: controller.isFullScreenSelection ? .activeThumb : .secondary, compact: true))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("选择全屏录制 (⌘A)", "Select Full Screen (⌘A)", in: l))

            Rectangle()
                .fill(p.cardBorder)
                .frame(width: 1, height: 15)

            // Format switcher: MP4 (H.264) / MOV (HEVC + Alpha) / GIF
            HStack(spacing: 2) {
                ForEach(RecordingFormat.allCases, id: \.rawValue) { fmt in
                    Button(fmt.displayName) {
                        controller.setFormat(fmt)
                    }
                    .buttonStyle(RecordingBarPillStyle(role: cfg.format == fmt ? .activeThumb : .secondary, compact: true))
                    .help(fmt.detailedTitle)
                }
            }

            if hasAudioFormat {
                Button("\(cfg.frameRate.shortTitle)fps") {
                    controller.toggleFrameRate()
                }
                .buttonStyle(RecordingBarPillStyle(role: cfg.frameRate == .fps60 ? .activeThumb : .secondary, compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("切换帧率 (30 / 60 FPS)", "Toggle Frame Rate (30 / 60 FPS)", in: l))
            }

            // System Audio toggle
            Button {
                controller.toggleSystemAudio()
            } label: {
                Image(systemName: cfg.captureSystemAudio && hasAudioFormat ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(RecordingBarPillStyle(role: (cfg.captureSystemAudio && hasAudioFormat) ? .activeThumb : .secondary, compact: true))
            .disabled(!hasAudioFormat)
            .help(L10n.tr(
                cfg.captureSystemAudio ? "系统声音：已开启" : "系统声音：已关闭",
                cfg.captureSystemAudio ? "System Audio: On" : "System Audio: Off",
                in: l
            ))

            // Microphone toggle
            Button {
                controller.toggleMicrophone()
            } label: {
                Image(systemName: cfg.captureMicrophone && hasAudioFormat ? "mic.fill" : "mic.slash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(RecordingBarPillStyle(role: (cfg.captureMicrophone && hasAudioFormat) ? .activeThumb : .secondary, compact: true))
            .disabled(!hasAudioFormat)
            .help(L10n.tr(
                cfg.captureMicrophone ? "麦克风：已开启" : "麦克风：已关闭",
                cfg.captureMicrophone ? "Microphone: On" : "Microphone: Off",
                in: l
            ))

            // Mouse Cursor toggle
            Button {
                controller.toggleShowCursor()
            } label: {
                Image(systemName: cfg.showCursor ? "cursorarrow" : "cursorarrow.slash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(RecordingBarPillStyle(role: cfg.showCursor ? .activeThumb : .secondary, compact: true))
            .help(L10n.tr(
                cfg.showCursor ? "显示鼠标光标：已开启" : "显示鼠标光标：已关闭",
                cfg.showCursor ? "Show Cursor: On" : "Show Cursor: Off",
                in: l
            ))

            // Mouse Click Ripple Highlight toggle
            Button {
                controller.toggleHighlightClicks()
            } label: {
                Image(systemName: cfg.highlightClicks ? "smallcircle.filled.circle" : "circle.dotted")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(RecordingBarPillStyle(role: cfg.highlightClicks ? .activeThumb : .secondary, compact: true))
            .help(L10n.tr(
                cfg.highlightClicks ? "鼠标点击高亮：已开启" : "鼠标点击高亮：已关闭",
                cfg.highlightClicks ? "Click Highlight: On" : "Click Highlight: Off",
                in: l
            ))

            Rectangle()
                .fill(p.cardBorder)
                .frame(width: 1, height: 15)

            Button {
                controller.beginLiveRecording()
            } label: {
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 6.5, height: 6.5)
                    Text(controller.selectionTopDown == nil
                         ? L10n.tr("全屏录制", "Record Full", in: l)
                         : L10n.tr("开始录制", "Record", in: l))
                        .lineLimit(1)
                }
            }
            .buttonStyle(RecordingBarPillStyle(role: .recordPrimary))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("开始录制 (Enter)", "Start Recording (Enter)", in: l))

            Button {
                controller.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(p.inkSecondary)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("取消 (Esc)", "Cancel (Esc)", in: l))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .fill(p.cardBg.opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - 2. Active Live Recording Control Bar (`RecordingActiveControlBarView`)

struct RecordingActiveControlBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: ScreenRecordingSessionController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage
        let isPaused = (controller.phase == .paused)
        let isFinalizing = (controller.phase == .finalizing)
        let cfg = controller.recordingConfig
        let countdownRemaining: Int? = {
            if case .countdown(let sec) = controller.phase { return sec }
            return nil
        }()

        HStack(spacing: 7) {
            HStack(spacing: 6) {
                if isFinalizing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
                } else {
                    Circle()
                        .fill(isPaused || countdownRemaining != nil
                              ? p.statusWarn
                              : Color(.sRGB, red: 0.93, green: 0.24, blue: 0.24, opacity: 1.0))
                        .frame(width: 7.5, height: 7.5)
                }

                if let sec = countdownRemaining {
                    Text(L10n.tr("准备开录 \(sec)…", "Starting in \(sec)…", in: l))
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(p.inkPrimary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(controller.formattedTimer)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(p.inkPrimary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text(cfg.format.displayName)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(p.inkSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(p.subtleSurface)
                    )

                if controller.selectedWindowID != nil {
                    Image(systemName: "macwindow")
                        .font(.system(size: 10))
                        .foregroundStyle(p.inkSecondary)
                }
                if cfg.format.supportsAudio && cfg.captureSystemAudio {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(p.inkSecondary)
                }
                if cfg.format.supportsAudio && cfg.captureMicrophone && controller.statusHint.isEmpty {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(p.inkSecondary)
                }

                if !controller.statusHint.isEmpty {
                    Text(controller.statusHint)
                        .font(.system(size: 11))
                        .foregroundStyle(p.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if isPaused {
                    Text(L10n.tr("已暂停", "Paused", in: l))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(p.statusWarn)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            Spacer(minLength: 6)

            if !isFinalizing {
                if countdownRemaining == nil {
                    Button {
                        controller.togglePause()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(isPaused ? L10n.tr("继续", "Resume", in: l) : L10n.tr("暂停", "Pause", in: l))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(RecordingBarPillStyle(role: isPaused ? .activeThumb : .secondary))
                    .fixedSize(horizontal: true, vertical: false)

                    Button {
                        let forceDialog = NSEvent.modifierFlags.contains(.option)
                        controller.finishAndSave(forceDialog: forceDialog)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(L10n.tr("完成", "Done", in: l))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(RecordingBarPillStyle(role: .stopPrimary))
                    .fixedSize(horizontal: true, vertical: false)
                    .help(L10n.tr(
                        "结束并保存录屏（按住 ⌥ 另存为）",
                        "Stop & save recording (hold ⌥ for Save As)",
                        in: l
                    ))
                }

                Button {
                    controller.cancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(p.inkSecondary)
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("取消并丢弃录屏", "Cancel & discard recording", in: l))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .fill(p.cardBg.opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
    }
}
