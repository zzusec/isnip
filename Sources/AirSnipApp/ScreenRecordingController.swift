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

private final class ClickRipplePanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Zero-Accessibility-permission mouse click ripple highlighter inspired by QuickRecorder & Kap.
/// Intentionally NOT added to `ScreenCaptureKit` excluded windows so tutorial viewers see crisp click feedback.
@MainActor
private final class MouseClickHighlighter {
    private var panel: ClickRipplePanel?
    private var ringView: ClickRippleView?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var fadeTask: Task<Void, Never>?
    var avoidRectProvider: (() -> NSRect?)?

    deinit {
        fadeTask?.cancel()
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
        }
        if let l = localMonitor {
            NSEvent.removeMonitor(l)
        }
    }

    var windowNumber: Int? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return num
    }

    func start() {
        guard globalMonitor == nil && localMonitor == nil else { return }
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
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] ev in
            MainActor.assumeIsolated {
                self?.handleMouseEvent(ev)
            }
            return ev
        }
    }

    func stop() {
        fadeTask?.cancel()
        fadeTask = nil
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let l = localMonitor {
            NSEvent.removeMonitor(l)
            localMonitor = nil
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
        let p = ClickRipplePanel(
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
        let side: CGFloat = 52
        let frame = NSRect(x: round(loc.x - side * 0.5), y: round(loc.y - side * 0.5), width: side, height: side)

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if let avoid = avoidRectProvider?(), avoid.contains(loc) {
                return
            }
            ensurePanel()
            guard let panel, let ringView else { return }
            fadeTask?.cancel()
            ringView.isRightClick = (event.type == .rightMouseDown)
            ringView.progress = 0.0
            ringView.isHeld = true
            ringView.needsDisplay = true
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()

        case .leftMouseDragged, .rightMouseDragged:
            if let panel, panel.isVisible {
                panel.setFrameOrigin(frame.origin)
            }

        case .leftMouseUp, .rightMouseUp:
            guard let panel, let ringView, panel.isVisible else { return }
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
    @Published public private(set) var targetMode: TargetMode = .area
    @Published public private(set) var recordingConfig: RecordingConfig
    @Published public private(set) var selectedScreen: NSScreen?
    @Published public private(set) var selectionTopDown: ASRect?
    @Published public private(set) var isFullScreenSelection: Bool = false
    @Published public private(set) var selectedWindowID: UInt32?
    @Published public private(set) var selectedWindowOwnerName: String?
    @Published public private(set) var hoveredWindowPreview: WindowSnapCandidate?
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
    private var countdownLocalEscMonitor: Any?
    private var countdownGlobalEscMonitor: Any?
    private var countdownRegisteredTransientEsc: Bool = false
    private var streamStoppedDuringStartupError: Error?
    private var activeSegmentStartUptime: TimeInterval?
    private var accumulatedElapsedSeconds: TimeInterval = 0

    public var onRecordingConfigChanged: ((RecordingConfig) -> Void)?
    public var onRecordingStateChanged: ((Phase, TimeInterval) -> Void)?
    public var onFinishRecording: ((ScreenRecordingOutcome, Bool) -> Void)?
    public var onGIFConversionFailedWithSource: ((URL, Double, Int, Int, String) -> Void)?
    public var onCancel: (() -> Void)?

    public init(config: AirSnipConfig) {
        self.recordingConfig = config.recording
        self.appLanguage = config.language
        self.theme = config.theme
    }

    deinit {
        timerTask?.cancel()
        countdownTask?.cancel()
        if let l = countdownLocalEscMonitor {
            NSEvent.removeMonitor(l)
        }
        if let g = countdownGlobalEscMonitor {
            NSEvent.removeMonitor(g)
        }
        if countdownRegisteredTransientEsc {
            Task { @MainActor in
                GlobalHotkeyManager.shared?.unregisterTransientHotKeys()
            }
        }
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

    /// Interactive live framing mode (`⌃V` or Menu "屏幕录像" / "窗体录像").
    public enum TargetMode: String, CaseIterable, Equatable {
        case area
        case window
        case fullScreen

        public func title(in lang: AppLanguage) -> String {
            switch self {
            case .area: return lang.isEnglish ? "Area" : "区域"
            case .window: return lang.isEnglish ? "Window" : "窗体"
            case .fullScreen: return lang.isEnglish ? "Full" : "全屏"
            }
        }

        public var symbolName: String {
            switch self {
            case .area: return "viewfinder"
            case .window: return "macwindow"
            case .fullScreen: return "display"
            }
        }
    }

    public func startInteractiveSelection(initialTargetMode: TargetMode = .area) {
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
        targetMode = initialTargetMode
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
        if initialTargetMode == .window {
            activateWindowTargetMode(on: initialScreen)
        } else if initialTargetMode == .fullScreen {
            selectFullScreen()
        } else {
            if let entry = selectionPanels.first(where: { $0.screen == initialScreen }) {
                hoveredWindowPreview = entry.view.currentHoveredWindow
            }
            refreshOutputDimensions()
        }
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
            hoveredWindowPreview = nil
            targetMode = .window
        } else {
            selectedWindowID = nil
            selectedWindowOwnerName = nil
            if isFullScreen {
                targetMode = .fullScreen
            } else if rect != nil {
                targetMode = .area
            }
        }
        for entry in selectionPanels where entry.screen != screen {
            entry.view.clearSelectionSilently()
        }
        for entry in selectionPanels where entry.screen == screen {
            entry.view.syncSelectionFromController(rect, forceWindowMode: targetMode == .window)
        }
        refreshOutputDimensions()
        repositionSetupBarWindow()
    }

    public func updateHoveredWindowPreview(on screen: NSScreen, candidate: WindowSnapCandidate?) {
        if selectedScreen == nil || selectedScreen == screen {
            hoveredWindowPreview = candidate
            if selectionTopDown == nil {
                refreshOutputDimensions()
            }
        }
    }

    fileprivate func activateHoveredScreen(_ screen: NSScreen, hoveredCandidate: WindowSnapCandidate?) {
        guard phase == .selecting, selectionTopDown == nil else { return }
        let changedScreen = (selectedScreen != screen)
        selectedScreen = screen
        hoveredWindowPreview = hoveredCandidate
        if changedScreen {
            for entry in selectionPanels where entry.screen != screen {
                entry.view.clearHoverForInactiveScreen()
            }
        }
        refreshOutputDimensions()
        if changedScreen {
            repositionSetupBarWindow(animated: true)
        }
    }

    public func setTargetMode(_ mode: TargetMode) {
        switch mode {
        case .area:
            targetMode = .area
            selectedWindowID = nil
            selectedWindowOwnerName = nil
            isFullScreenSelection = false
            selectionTopDown = nil
            for entry in selectionPanels {
                entry.view.setPureWindowPickerMode(false)
                entry.view.clearSelectionSilently()
            }
            if let screen = selectedScreen,
               let entry = selectionPanels.first(where: { $0.screen == screen }) {
                hoveredWindowPreview = entry.view.currentHoveredWindow
            }
            refreshOutputDimensions()
            repositionSetupBarWindow()

        case .window:
            let targetScr = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? selectedScreen
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let targetScr {
                activateWindowTargetMode(on: targetScr)
            }

        case .fullScreen:
            selectFullScreen()
        }
    }

    fileprivate func activateWindowTargetMode(on screen: NSScreen) {
        targetMode = .window
        selectedScreen = screen
        isFullScreenSelection = false
        selectionTopDown = nil
        selectedWindowID = nil
        selectedWindowOwnerName = nil
        for entry in selectionPanels {
            entry.view.setPureWindowPickerMode(true)
            if entry.screen == screen {
                entry.view.resetToWindowHoverMode()
            } else {
                entry.view.clearSelectionSilently()
                entry.view.clearHoverForInactiveScreen()
            }
        }
        if let entry = selectionPanels.first(where: { $0.screen == screen }) {
            hoveredWindowPreview = entry.view.currentHoveredWindow ?? entry.view.frontmostWindowCandidate
            entry.panel.makeKeyAndOrderFront(nil)
            entry.panel.makeFirstResponder(entry.view)
        } else {
            hoveredWindowPreview = nil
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
        targetMode = .fullScreen
        for entry in selectionPanels {
            entry.view.setPureWindowPickerMode(false)
        }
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
        guard targetMode != .window && selectedWindowID == nil else { return }
        recordingConfig.highlightClicks.toggle()
        onRecordingConfigChanged?(recordingConfig)
    }

    private func refreshOutputDimensions() {
        let screen = selectedScreen ?? NSScreen.main ?? NSScreen.screens.first
        let scale = max(1.0, Double(screen?.backingScaleFactor ?? 2.0))
        let rect = selectionTopDown
            ?? hoveredWindowPreview?.rect
            ?? ASRect(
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
        appLanguage.isEnglish ? 696 : 656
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

    fileprivate func repositionSetupBarWindow(animated: Bool = false) {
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
        let targetFrame = NSRect(x: barX, y: barY, width: barW, height: barH)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                win.animator().setFrame(targetFrame, display: true)
            }
        } else {
            win.setFrame(targetFrame, display: true)
        }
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
        var targetWinID = selectedWindowID

        if let sel = selectionTopDown, sel.width >= 16 && sel.height >= 16 {
            if targetMode == .window && targetWinID == nil {
                if let fallbackWin = hoveredWindowPreview
                    ?? selectionPanels.first(where: { $0.screen == screen })?.view.currentHoveredWindow
                    ?? selectionPanels.first(where: { $0.screen == screen })?.view.frontmostWindowCandidate,
                   fallbackWin.windowID != 0 {
                    targetWinID = fallbackWin.windowID
                    selectedWindowID = fallbackWin.windowID
                    selectedWindowOwnerName = fallbackWin.ownerName
                    region = fallbackWin.rect.clampedToBounds(width: fullRect.width, height: fullRect.height)
                    fullScreen = false
                } else {
                    ToastHUD.show(
                        L10n.tr("当前未选中有效录制窗口", "No valid target window selected", in: appLanguage),
                        symbol: "macwindow",
                        tint: .systemOrange,
                        duration: 2.4
                    )
                    return
                }
            } else {
                region = sel.clampedToBounds(width: fullRect.width, height: fullRect.height)
                fullScreen = (targetWinID == nil) && (isFullScreenSelection
                    || (abs(region.width - fullRect.width) < 2.0 && abs(region.height - fullRect.height) < 2.0))
            }
        } else if targetMode == .window,
                  let hovered = hoveredWindowPreview
                      ?? selectionPanels.first(where: { $0.screen == screen })?.view.currentHoveredWindow
                      ?? selectionPanels.first(where: { $0.screen == screen })?.view.frontmostWindowCandidate,
                  hovered.windowID != 0 {
            region = hovered.rect.clampedToBounds(width: fullRect.width, height: fullRect.height)
            targetWinID = hovered.windowID
            selectedWindowID = hovered.windowID
            selectedWindowOwnerName = hovered.ownerName
            fullScreen = false
        } else if targetMode == .window {
            ToastHUD.show(
                L10n.tr("当前屏幕没有可录制的窗口", "No recordable window found on this display", in: appLanguage),
                symbol: "macwindow",
                tint: .systemOrange,
                duration: 2.4
            )
            return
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
            installCountdownEscMonitors()
            countdownTask?.cancel()
            countdownTask = Task { @MainActor [weak self] in
                for remaining in stride(from: countdownSecs, through: 1, by: -1) {
                    guard !Task.isCancelled, let self, case .countdown = self.phase else { return }
                    self.phase = .countdown(remaining)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard !Task.isCancelled, let self, case .countdown = self.phase else { return }
                self.removeCountdownEscMonitors()
                self.launchCaptureEngine(screen: screen, region: region, fullScreen: fullScreen, windowID: targetWinID)
            }
        } else {
            launchCaptureEngine(screen: screen, region: region, fullScreen: fullScreen, windowID: targetWinID)
        }
    }

    private func installCountdownEscMonitors() {
        removeCountdownEscMonitors()
        countdownLocalEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if Int(ev.keyCode) == kVK_Escape {
                MainActor.assumeIsolated {
                    self?.cancel()
                }
                return nil
            }
            return ev
        }
        countdownGlobalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if Int(ev.keyCode) == kVK_Escape {
                Task { @MainActor [weak self] in
                    self?.cancel()
                }
            }
        }
        if let hkMgr = GlobalHotkeyManager.shared {
            let registered = hkMgr.registerTransientHotKeys(
                [(id: 301, keyCode: kVK_Escape, modifiers: 0)]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.cancel()
                }
            }
            countdownRegisteredTransientEsc = !registered.isEmpty
        }
    }

    private func removeCountdownEscMonitors() {
        if let l = countdownLocalEscMonitor {
            NSEvent.removeMonitor(l)
            countdownLocalEscMonitor = nil
        }
        if let g = countdownGlobalEscMonitor {
            NSEvent.removeMonitor(g)
            countdownGlobalEscMonitor = nil
        }
        if countdownRegisteredTransientEsc {
            countdownRegisteredTransientEsc = false
            GlobalHotkeyManager.shared?.unregisterTransientHotKeys()
        }
    }

    private func launchCaptureEngine(
        screen: NSScreen,
        region: ASRect,
        fullScreen: Bool,
        windowID: UInt32?
    ) {
        removeCountdownEscMonitors()
        streamStoppedDuringStartupError = nil
        phase = .starting
        if recordingConfig.highlightClicks && windowID == nil {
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
                recEngine.onStreamStoppedUnexpectedly = { [weak self] err in
                    guard let self else { return }
                    switch self.phase {
                    case .starting:
                        self.streamStoppedDuringStartupError = err
                    case .recording, .paused:
                        self.finishAndSave(forceDialog: false)
                    default:
                        break
                    }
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
                if let startupStopErr = self.streamStoppedDuringStartupError {
                    self.streamStoppedDuringStartupError = nil
                    await recEngine.cancel()
                    throw startupStopErr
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
            if recordingConfig.highlightClicks && selectedWindowID == nil && !(engine?.isIsolatedWindowCapture ?? false) {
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
        removeCountdownEscMonitors()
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
            } catch let ScreenRecordingError.gifConversionFailedPreservingSource(message, preservedMP4URL) {
                self.teardownLiveRecordingWindows()
                self.phase = .stopped
                self.onRecordingStateChanged?(.stopped, 0)
                if let handler = self.onGIFConversionFailedWithSource {
                    handler(preservedMP4URL, self.elapsedSeconds, self.outputPixelWidth, self.outputPixelHeight, message)
                } else {
                    ToastHUD.show(
                        message,
                        symbol: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        duration: 3.4
                    )
                    self.onCancel?()
                }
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
        removeCountdownEscMonitors()
        streamStoppedDuringStartupError = nil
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
        for entry in selectionPanels {
            let num = entry.panel.windowNumber
            if num > 0 { ids.insert(num) }
        }
        if let id = setupBarWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = borderWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = controlWindow?.windowNumber, id > 0 { ids.insert(id) }

        for window in NSApp.windows {
            let num = window.windowNumber
            guard num > 0, num != clickWinID, !(window is ClickRipplePanel) else { continue }
            if window is LiveSelectionOverlayPanel
                || window is RecordingControlPanel
                || window is RecordingBorderPanel {
                ids.insert(num)
            } else if type(of: window) == NSPanel.self && window.level == .statusBar {
                // Exclude transient ToastHUD panels while preserving user desktop `PinPanel` windows in recordings.
                ids.insert(num)
            }
        }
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

    var currentHoveredWindow: WindowSnapCandidate? { hoveredWindow }
    var frontmostWindowCandidate: WindowSnapCandidate? { windowCandidates.first(where: { $0.windowID != 0 }) }

    private var isWindowTargetActive: Bool {
        (controller?.targetMode == .window) || (controller?.selectedWindowID != nil)
    }

    func setPureWindowPickerMode(_ enabled: Bool) {
        windowPickerMode = enabled
        windowDepthIndex = 0
        if enabled && selection == nil {
            hoveredWindow = resolveHoveredWindow(at: cursorPoint) ?? frontmostWindowCandidate
        }
        needsDisplay = true
    }

    func resetToWindowHoverMode() {
        selection = nil
        windowPickerMode = true
        windowDepthIndex = 0
        let globalMouse = NSEvent.mouseLocation
        let sf = targetScreen.frame
        if sf.contains(globalMouse) {
            cursorPoint = ASPoint(Double(globalMouse.x - sf.minX), Double(sf.maxY - globalMouse.y))
            hoveredWindow = resolveHoveredWindow(at: cursorPoint) ?? frontmostWindowCandidate
        } else {
            hoveredWindow = frontmostWindowCandidate
        }
        needsDisplay = true
    }

    func clearHoverForInactiveScreen() {
        if selection == nil && hoveredWindow != nil {
            hoveredWindow = nil
            needsDisplay = true
        }
    }

    func clearSelectionSilently() {
        selection = nil
        hoveredWindow = resolveHoveredWindow(at: cursorPoint)
        needsDisplay = true
    }

    func syncSelectionFromController(_ rect: ASRect?, forceWindowMode: Bool = false) {
        selection = rect
        windowPickerMode = forceWindowMode
        if rect != nil && !forceWindowMode {
            hoveredWindow = nil
        }
        needsDisplay = true
    }

    private func resolveHoveredWindow(at pt: ASPoint) -> WindowSnapCandidate? {
        guard windowPickerMode || windowSnapEnabled || isWindowTargetActive else { return nil }
        return WindowSnapResolver.resolveCandidate(
            at: pt,
            candidatesFrontToBack: windowCandidates,
            allowMaximizedSnap: true,
            depthIndex: windowDepthIndex
        )
    }

    private func hitResizeHandle(at pt: ASPoint, in rect: ASRect) -> ResizeHandle? {
        guard !isWindowTargetActive, controller?.isFullScreenSelection != true else { return nil }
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
        let isWindowTarget = isWindowTargetActive || (selection == nil && hoveredWindow != nil)
        let lang = controller?.appLanguage ?? L10n.current

        ctx.saveGState()
        if let r = activeRect {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(r.cgRect)
            ctx.addPath(path)
            ctx.clip(using: .evenOdd)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.34))
            ctx.fill(bounds)
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24))
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if isWindowTargetActive,
           selection != nil,
           let hw = hoveredWindow,
           hw.windowID != 0,
           hw.windowID != controller?.selectedWindowID {
            let hoverCG = hw.rect.cgRect
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55))
            ctx.setLineWidth(2.4)
            ctx.stroke(hoverCG.insetBy(dx: -1.5, dy: -1.5))
            ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.26, blue: 0.26, alpha: 0.86))
            ctx.setLineWidth(1.6)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.stroke(hoverCG.insetBy(dx: -0.75, dy: -0.75))
            ctx.restoreGState()
        }

        if let r = activeRect {
            let cgR = r.cgRect

            if isWindowTarget {
                // Distinct coral-red + crisp white dual-contrast frame for Window Recording targets
                ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
                ctx.setLineWidth(2.4)
                ctx.stroke(cgR.insetBy(dx: -2.0, dy: -2.0))

                ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.26, blue: 0.26, alpha: 0.96))
                ctx.setLineWidth(2.0)
                ctx.stroke(cgR.insetBy(dx: -0.75, dy: -0.75))
            } else {
                ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
                ctx.setLineWidth(2.0)
                ctx.stroke(cgR.insetBy(dx: -1.5, dy: -1.5))

                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
                ctx.setLineWidth(1.5)
                ctx.stroke(cgR.insetBy(dx: -0.5, dy: -0.5))
            }

            if let sel = selection, !isWindowTargetActive, controller?.isFullScreenSelection != true {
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

            if let lockedWinID = controller?.selectedWindowID, lockedWinID != 0 {
                let owner = (controller?.selectedWindowOwnerName).flatMap { $0.isEmpty ? nil : $0 }
                    ?? L10n.tr("当前窗口", "Window", in: lang)
                let mainText = "\(owner) · \(dims.width) × \(dims.height)"
                let hintText = L10n.tr("✓ 已锁定独立窗体（防遮挡）· Enter 开录", "✓ Window locked (occlusion-free) · Enter to record", in: lang)
                drawTargetCalloutPill(
                    in: ctx,
                    badgeTag: L10n.tr("窗体录像", "WINDOW", in: lang),
                    mainText: mainText,
                    hintText: hintText,
                    aboveRect: cgR
                )
            } else if selection == nil, let hw = hoveredWindow {
                let owner = hw.ownerName.isEmpty ? L10n.tr("应用窗口", "App Window", in: lang) : hw.ownerName
                let titleSuffix: String = {
                    let t = hw.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, t != owner else { return "" }
                    let clipped = t.count > 18 ? String(t.prefix(18)) + "…" : t
                    return " (\(clipped))"
                }()
                let mainText = "\(owner)\(titleSuffix) · \(dims.width) × \(dims.height)"
                let hintText = L10n.tr("单击选定窗体 · 双击直接开录", "Click to lock · Double-click to record", in: lang)
                drawTargetCalloutPill(
                    in: ctx,
                    badgeTag: L10n.tr("窗体录像", "WINDOW", in: lang),
                    mainText: mainText,
                    hintText: hintText,
                    aboveRect: cgR
                )
            } else if controller?.isFullScreenSelection == true {
                drawTargetCalloutPill(
                    in: ctx,
                    badgeTag: L10n.tr("全屏录像", "FULL", in: lang),
                    mainText: "\(dims.width) × \(dims.height)",
                    hintText: L10n.tr("Enter 开录 · 按 Space 可切换窗体录像", "Enter to record · Press Space for Window Mode", in: lang),
                    aboveRect: cgR
                )
            } else {
                drawTargetCalloutPill(
                    in: ctx,
                    badgeTag: L10n.tr("区域录像", "AREA", in: lang),
                    mainText: "\(dims.width) × \(dims.height)",
                    hintText: L10n.tr("拖动控制柄调整 · Enter 开录", "Drag handles to resize · Enter to record", in: lang),
                    aboveRect: cgR
                )
            }
        }

        drawTopGuideBanner(in: ctx, lang: lang)
    }

    private func drawTopGuideBanner(in ctx: CGContext, lang: AppLanguage) {
        let mode = controller?.targetMode ?? .area
        let titleTag: String
        let guideText: String
        switch mode {
        case .window:
            titleTag = L10n.tr("❐ 窗体录像模式", "❐ Window Recording", in: lang)
            guideText = L10n.tr(
                "移动悬停并单击切换目标窗体（防遮挡） ·  双击或按 Enter 开录  ·  Tab 切换叠放窗口  ·  按 Space 切换区域框选",
                "Hover & click any window (occlusion-free)  ·  Double-click or Enter to record  ·  Tab cycles stacked windows  ·  Space: Area Mode",
                in: lang
            )
        case .area:
            titleTag = L10n.tr("屏幕与窗体录像", "Screen & Window Record", in: lang)
            guideText = L10n.tr(
                "拖拽框选区域  ·  单击任意窗口即可「窗体录像」  ·  按 Space 切换窗体模式  ·  Tab 切换下层叠放窗口",
                "Drag for custom area  ·  Click any window for Window Recording  ·  Space: Window Mode  ·  Tab: Cycle stacked windows",
                in: lang
            )
        case .fullScreen:
            titleTag = L10n.tr("⛶ 全屏录像模式", "⛶ Full Screen Recording", in: lang)
            guideText = L10n.tr(
                "按 Enter 开录全屏  ·  按 Space 或点击下方「窗体」可切换独立窗体录像",
                "Press Enter to record full screen  ·  Press Space or click 'Window' below for Window Recording",
                in: lang
            )
        }

        let tagFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
        let bodyFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        let tagAttrs: [NSAttributedString.Key: Any] = [.font: tagFont, .foregroundColor: NSColor.white]
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: NSColor(srgbRed: 0.93, green: 0.93, blue: 0.95, alpha: 1.0)
        ]

        let nsTag = titleTag as NSString
        let nsBody = guideText as NSString
        let tagSize = nsTag.size(withAttributes: tagAttrs)
        let bodySize = nsBody.size(withAttributes: bodyAttrs)

        let tagPillW = ceil(tagSize.width + 16)
        let tagPillH: CGFloat = 21
        let bannerH: CGFloat = 34
        let bannerW = min(bounds.width - 32, ceil(tagPillW + bodySize.width + 34))
        let bannerX = round((bounds.width - bannerW) * 0.5)
        let bannerY: CGFloat = 42
        let bannerRect = CGRect(x: bannerX, y: bannerY, width: bannerW, height: bannerH)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 14, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.32))
        let bgPath = CGPath(roundedRect: bannerRect, cornerWidth: 9.5, cornerHeight: 9.5, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 0.92))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let tagRect = CGRect(
            x: bannerRect.minX + 7,
            y: round(bannerRect.midY - tagPillH * 0.5),
            width: tagPillW,
            height: tagPillH
        )
        let tagPath = CGPath(roundedRect: tagRect, cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
        ctx.addPath(tagPath)
        ctx.setFillColor(
            mode == .window
                ? CGColor(srgbRed: 0.91, green: 0.23, blue: 0.23, alpha: 1.0)
                : CGColor(srgbRed: 0.24, green: 0.24, blue: 0.28, alpha: 1.0)
        )
        ctx.fillPath()
        ctx.restoreGState()

        nsTag.draw(
            at: NSPoint(x: round(tagRect.midX - tagSize.width * 0.5), y: round(tagRect.midY - tagSize.height * 0.5)),
            withAttributes: tagAttrs
        )
        nsBody.draw(
            at: NSPoint(x: tagRect.maxX + 10, y: round(bannerRect.midY - bodySize.height * 0.5)),
            withAttributes: bodyAttrs
        )
    }

    private func drawTargetCalloutPill(
        in ctx: CGContext,
        badgeTag: String,
        mainText: String,
        hintText: String,
        aboveRect rect: CGRect
    ) {
        let tagFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
        let mainFont = OverlayCanvasView.magnifierFont
        let hintFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)

        let tagAttrs: [NSAttributedString.Key: Any] = [.font: tagFont, .foregroundColor: NSColor.white]
        let mainAttrs: [NSAttributedString.Key: Any] = [.font: mainFont, .foregroundColor: NSColor.white]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: hintFont,
            .foregroundColor: NSColor(srgbRed: 0.80, green: 0.81, blue: 0.85, alpha: 1.0)
        ]

        let nsTag = badgeTag as NSString
        let nsMain = mainText as NSString
        let nsHint = hintText as NSString
        let tagSize = nsTag.size(withAttributes: tagAttrs)
        let mainSize = nsMain.size(withAttributes: mainAttrs)
        let hintSize = nsHint.size(withAttributes: hintAttrs)

        let tagW = ceil(tagSize.width + 12)
        let tagH: CGFloat = 17
        let pillH: CGFloat = 26
        let pillW = min(bounds.width - 16, ceil(tagW + mainSize.width + hintSize.width + 34))
        let pillX = max(8, min(bounds.width - pillW - 8, rect.minX))
        let pillY: CGFloat
        if rect.minY - pillH - 7 >= 84 {
            pillY = rect.minY - pillH - 7
        } else if rect.minY - pillH - 7 >= 8 && (rect.minX > bounds.midX + 180 || rect.maxX < bounds.midX - 180) {
            pillY = rect.minY - pillH - 7
        } else {
            pillY = max(84, rect.minY + 8)
        }
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        ctx.saveGState()
        let path = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 0.92))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let tagRect = CGRect(x: pillRect.minX + 6, y: round(pillRect.midY - tagH * 0.5), width: tagW, height: tagH)
        let tagPath = CGPath(roundedRect: tagRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
        ctx.addPath(tagPath)
        ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.23, blue: 0.23, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        nsTag.draw(
            at: NSPoint(x: round(tagRect.midX - tagSize.width * 0.5), y: round(tagRect.midY - tagSize.height * 0.5)),
            withAttributes: tagAttrs
        )
        let mainX = tagRect.maxX + 8
        nsMain.draw(
            at: NSPoint(x: mainX, y: round(pillRect.midY - mainSize.height * 0.5)),
            withAttributes: mainAttrs
        )
        let hintX = mainX + ceil(mainSize.width) + 10
        if hintX + hintSize.width <= pillRect.maxX - 6 {
            nsHint.draw(
                at: NSPoint(x: hintX, y: round(pillRect.midY - hintSize.height * 0.5)),
                withAttributes: hintAttrs
            )
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = ASPoint(convert(event.locationInWindow, from: nil))
        cursorPoint = pt

        if let ctrl = controller, ctrl.selectionTopDown == nil {
            if ctrl.selectedScreen != targetScreen {
                let nextHover = resolveHoveredWindow(at: pt)
                hoveredWindow = nextHover
                window?.makeKeyAndOrderFront(nil)
                window?.makeFirstResponder(self)
                ctrl.activateHoveredScreen(targetScreen, hoveredCandidate: nextHover)
                needsDisplay = true
                updateCursor(at: pt)
                return
            } else if window?.isKeyWindow != true {
                window?.makeKeyAndOrderFront(nil)
                window?.makeFirstResponder(self)
            }
        }

        if selection == nil || isWindowTargetActive {
            let nextHover = resolveHoveredWindow(at: pt)
            if nextHover != hoveredWindow {
                hoveredWindow = nextHover
                if selection == nil {
                    controller?.updateHoveredWindowPreview(on: targetScreen, candidate: nextHover)
                }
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

        // In dedicated `.window` mode (or when an isolated window is selected), allow click-switching windows without degrading to `.area`.
        if isWindowTargetActive {
            if event.clickCount == 2 {
                if let cand = resolveHoveredWindow(at: pt) ?? hoveredWindow, cand.windowID != 0 {
                    selection = cand.rect
                    hoveredWindow = cand
                    controller?.updateSelection(on: targetScreen, rect: cand.rect, isFullScreen: false, windowCandidate: cand)
                    controller?.beginLiveRecording()
                    return
                }
                if let sel = selection, sel.contains(pt) {
                    controller?.beginLiveRecording()
                    return
                }
            }
            dragState = .creating(origin: pt, moved: false)
            return
        }

        if let sel = selection {
            if event.clickCount == 2 && sel.contains(pt) {
                controller?.beginLiveRecording()
                return
            }
            if let h = hitResizeHandle(at: pt, in: sel) {
                dragState = .resizing(handle: h, initialRect: sel)
                return
            }
            if sel.contains(pt) && controller?.isFullScreenSelection != true {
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
            if isWindowTargetActive {
                let nextHover = resolveHoveredWindow(at: pt)
                if nextHover != hoveredWindow {
                    hoveredWindow = nextHover
                    if selection == nil {
                        controller?.updateHoveredWindowPreview(on: targetScreen, candidate: nextHover)
                    }
                    needsDisplay = true
                }
                updateCursor(at: pt)
                return
            }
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
            if isWindowTargetActive {
                if let cand = resolveHoveredWindow(at: pt) ?? hoveredWindow, cand.windowID != 0 {
                    selection = cand.rect
                    hoveredWindow = cand
                    controller?.updateSelection(on: targetScreen, rect: cand.rect, isFullScreen: false, windowCandidate: cand)
                    needsDisplay = true
                }
            } else if !moved {
                if let cand = hoveredWindow ?? resolveHoveredWindow(at: pt) {
                    selection = cand.rect
                    hoveredWindow = cand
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
            if !event.isARepeat {
                let nextMode: ScreenRecordingSessionController.TargetMode =
                    (controller?.targetMode == .window) ? .area : .window
                controller?.setTargetMode(nextMode)
            }
        case kVK_Tab:
            let hits = WindowSnapResolver.candidatesContaining(
                at: cursorPoint,
                candidatesFrontToBack: windowCandidates,
                allowMaximizedSnap: true
            )
            if hits.count > 1 {
                windowDepthIndex += shift ? -1 : 1
                if let cand = resolveHoveredWindow(at: cursorPoint) {
                    if controller?.targetMode == .window || controller?.selectedWindowID != nil {
                        selection = cand.rect
                        hoveredWindow = nil
                        controller?.updateSelection(on: targetScreen, rect: cand.rect, isFullScreen: false, windowCandidate: cand)
                    } else {
                        hoveredWindow = cand
                        controller?.updateHoveredWindowPreview(on: targetScreen, candidate: cand)
                    }
                    needsDisplay = true
                }
            }
        case kVK_Delete, kVK_ForwardDelete:
            if selection != nil {
                if controller?.targetMode == .window || controller?.selectedWindowID != nil {
                    controller?.activateWindowTargetMode(on: targetScreen)
                } else {
                    selection = nil
                    hoveredWindow = resolveHoveredWindow(at: cursorPoint)
                    controller?.updateSelection(on: targetScreen, rect: nil, isFullScreen: false, windowCandidate: nil)
                    needsDisplay = true
                }
            }
        case kVK_ANSI_A where flags.contains(.command):
            controller?.selectFullScreen()
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            guard !isWindowTargetActive, controller?.isFullScreenSelection != true, var sel = selection else { return }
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
        if isWindowTargetActive {
            if hoveredWindow != nil || (selection?.contains(pt) == true) {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }
        if let sel = selection {
            if let h = hitResizeHandle(at: pt, in: sel) {
                DirectionalResizeCursor.cursor(for: h).set()
                return
            }
            if sel.contains(pt) && controller?.isFullScreenSelection != true {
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

    private var primaryRecordLabel: String {
        let l = controller.appLanguage
        if controller.selectedWindowID != nil || (controller.targetMode == .window && controller.hoveredWindowPreview != nil) {
            return L10n.tr("录制窗体", "Record Window", in: l)
        }
        if controller.isFullScreenSelection || controller.selectionTopDown == nil {
            return L10n.tr("全屏录制", "Record Full", in: l)
        }
        return L10n.tr("录制区域", "Record Area", in: l)
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage
        let cfg = controller.recordingConfig
        let hasAudioFormat = cfg.format.supportsAudio

        HStack(spacing: 5) {
            // Explicit 3-way target mode switcher: [ 区域 | 窗体 | 全屏 ]
            HStack(spacing: 2) {
                ForEach(ScreenRecordingSessionController.TargetMode.allCases, id: \.rawValue) { mode in
                    Button {
                        controller.setTargetMode(mode)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: mode.symbolName)
                                .font(.system(size: 10, weight: .semibold))
                            Text(mode.title(in: l))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(RecordingBarPillStyle(
                        role: controller.targetMode == mode ? .activeThumb : .secondary,
                        compact: true
                    ))
                    .fixedSize(horizontal: true, vertical: false)
                    .help({
                        switch mode {
                        case .area:
                            return L10n.tr("自由拖拽框选录制区域", "Drag to record a custom screen area", in: l)
                        case .window:
                            return L10n.tr("独立窗体录像（防遮挡，按 Space 快速切换，Tab 切换下层窗口）", "Occlusion-free Window Recording (Space to toggle, Tab to cycle windows)", in: l)
                        case .fullScreen:
                            return L10n.tr("全屏录制 (⌘A)", "Full Screen Recording (⌘A)", in: l)
                        }
                    }())
                }
            }

            Spacer(minLength: 4)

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

            // Mouse Click Ripple Highlight toggle (disabled in isolated window mode since single-window SCContentFilter excludes external overlays)
            let isWindowModeTarget = (controller.targetMode == .window) || (controller.selectedWindowID != nil)
            let clickHighlightActive = cfg.highlightClicks && !isWindowModeTarget
            Button {
                controller.toggleHighlightClicks()
            } label: {
                Image(systemName: clickHighlightActive ? "smallcircle.filled.circle" : "circle.dotted")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(RecordingBarPillStyle(role: clickHighlightActive ? .activeThumb : .secondary, compact: true))
            .disabled(isWindowModeTarget)
            .help(
                isWindowModeTarget
                    ? L10n.tr(
                        "独立窗体录制仅捕获目标单窗口，不包含外部点击波纹",
                        "Window recording captures only the target window and excludes external click ripples",
                        in: l
                    )
                    : L10n.tr(
                        cfg.highlightClicks ? "鼠标点击高亮：已开启" : "鼠标点击高亮：已关闭",
                        cfg.highlightClicks ? "Click Highlight: On" : "Click Highlight: Off",
                        in: l
                    )
            )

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
                    Text(primaryRecordLabel)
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
