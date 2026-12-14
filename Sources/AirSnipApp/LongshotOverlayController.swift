import AppKit
import Carbon
import SwiftUI
import AirSnipCore

private final class ControlBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class FullScreenBorderPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
public final class LongshotSessionController: ObservableObject {
    @Published public private(set) var pixelWidth: Int = 0
    @Published public private(set) var pixelHeight: Int = 0
    @Published public private(set) var segmentCount: Int = 0
    @Published public private(set) var canUndo: Bool = false
    @Published public private(set) var statusHint: String = ""
    @Published public private(set) var thumbnailImage: CGImage?
    @Published public private(set) var isAutoScrolling: Bool = false
    @Published public private(set) var needsAccessibilityAuth: Bool = false
    @Published public private(set) var reachedBottom: Bool = false
    @Published public private(set) var scrollSpeed: LongshotScrollSpeed

    private let screen: NSScreen
    private let viewportTopDown: ASRect
    private let backingScale: Double
    private let initialFallbackCrop: PixelBufferRGBA
    private var config: AirSnipConfig
    private let autoStartRequested: Bool
    private let captureFrame: (Set<Int>) async -> PixelBufferRGBA?

    private var canvas: LongshotCanvas?
    private var borderWindow: NSPanel?
    private var previewWindow: NSPanel?
    private var controlWindow: ControlBarPanel?
    private var captureLoopTask: Task<Void, Never>?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalScrollMonitor: Any?
    private var isFinalizing: Bool = false
    private(set) var isStopped = false
    private var finalCaptureTask: Task<Void, Never>?
    private var exportDeadlineTask: Task<Void, Never>?
    private var pendingExport: ((CGImage) -> Void)?

    private var pendingInitialDelayMs: UInt64 = 0
    private var pendingInitialWarp: Bool = false
    private(set) var pendingSettleRecapture: Bool = false
    private var consecutiveStillCount: Int = 0
    private var stillSince: TimeInterval?
    private var consecutiveFailureCount = 0
    private var adaptiveScale: Double = 1.0
    private var goodStepStreak: Int = 0

    public var onSpeedChanged: ((LongshotScrollSpeed) -> Void)?
    public var onFinishCopy: ((CGImage, Double) -> Void)?
    public var onFinishSave: ((CGImage, Double, Bool) -> Void)?
    public var onFinishEdit: ((CGImage, Double, NSScreen) -> Void)?
    public var onFinishOCR: ((CGImage) -> Void)?
    public var onCancel: (() -> Void)?

    public init(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        config: AirSnipConfig,
        autoStartScroll: Bool = false,
        captureFrame: ((Set<Int>) async -> PixelBufferRGBA?)? = nil
    ) {
        self.screen = screen
        self.viewportTopDown = viewportTopDown
        self.backingScale = max(1.0, Double(screen.backingScaleFactor))
        self.initialFallbackCrop = initialCrop
        self.config = config
        self.scrollSpeed = config.longshotScrollSpeed
        self.autoStartRequested = autoStartScroll
        self.captureFrame = captureFrame ?? { ids in
            await ScreenCaptureService.captureDisplayRegion(
                screen: screen, localTopDownRect: viewportTopDown, excludingWindowNumbers: ids
            )
        }
        self.pixelWidth = initialCrop.width
        self.pixelHeight = initialCrop.height

        let stitchCanvas = LongshotCanvas(
            width: initialCrop.width,
            frameHeight: initialCrop.height,
            params: LongshotParams(minRatio: 0.84, minFixedRows: 8),
            maxHeight: config.longshotMaxHeight
        )
        stitchCanvas.seed(initialCrop)
        self.canvas = stitchCanvas
        self.thumbnailImage = stitchCanvas.makeThumbnail(maxWidth: 160, maxHeight: 420)
    }

    deinit {
        captureLoopTask?.cancel()
        if let g = globalKeyMonitor { NSEvent.removeMonitor(g) }
        if let l = localKeyMonitor { NSEvent.removeMonitor(l) }
        if let s = globalScrollMonitor { NSEvent.removeMonitor(s) }
    }

    public func start() {
        guard !isStopped, captureLoopTask == nil else { return }
        setupWindows()
        installKeyMonitors()
        if autoStartRequested {
            if AccessibilityService.hasPermission() {
                beginAutoScrolling(initialDelayMs: 220)
            } else {
                needsAccessibilityAuth = true
                _ = AccessibilityService.requestPermissionPrompt()
                statusHint = L10n.tr("需辅助功能权限", "Accessibility required", in: config.language)
            }
        }
        startSessionLoop()
    }

    public func stopAndCleanup() {
        guard !isStopped else { return }
        isStopped = true
        isAutoScrolling = false
        pendingInitialWarp = false
        pendingInitialDelayMs = 0
        pendingSettleRecapture = false
        captureLoopTask?.cancel()
        captureLoopTask = nil
        GlobalHotkeyManager.shared?.unregisterTransientHotKeys()
        if let g = globalKeyMonitor { NSEvent.removeMonitor(g); globalKeyMonitor = nil }
        if let l = localKeyMonitor { NSEvent.removeMonitor(l); localKeyMonitor = nil }
        if let s = globalScrollMonitor { NSEvent.removeMonitor(s); globalScrollMonitor = nil }
        for window in [borderWindow, previewWindow, controlWindow].compactMap({ $0 }) {
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.close()
            window.contentView = nil
        }
        borderWindow = nil
        previewWindow = nil
        controlWindow = nil
        NSCursor.arrow.set()
    }

    public func toggleAutoScroll() {
        if isAutoScrolling {
            pauseAutoScrolling()
        } else {
            beginAutoScrolling(initialDelayMs: 90)
        }
    }

    public func beginAutoScrolling(initialDelayMs: UInt64 = 90) {
        guard !isStopped, !isFinalizing else { return }
        guard AccessibilityService.hasPermission() else {
            needsAccessibilityAuth = true
            isAutoScrolling = false
            _ = AccessibilityService.requestPermissionPrompt()
            statusHint = L10n.tr("需辅助功能权限", "Accessibility required", in: config.language)
            return
        }
        needsAccessibilityAuth = false
        reachedBottom = false
        consecutiveStillCount = 0
        stillSince = nil
        consecutiveFailureCount = 0
        adaptiveScale = 1.0
        goodStepStreak = 0
        pendingInitialDelayMs = initialDelayMs
        pendingInitialWarp = true
        isAutoScrolling = true
        statusHint = ""
    }

    public func pauseAutoScrolling(customHint: String? = nil) {
        isAutoScrolling = false
        statusHint = customHint ?? ""
    }

    public func setScrollSpeed(_ speed: LongshotScrollSpeed) {
        guard scrollSpeed != speed else { return }
        scrollSpeed = speed
        config.longshotScrollSpeed = speed
        onSpeedChanged?(speed)
    }

    public func cycleScrollSpeed() {
        setScrollSpeed(scrollSpeed.next)
    }

    public func openAccessibilityAuthorization() {
        _ = AccessibilityService.requestPermissionPrompt()
        AccessibilityService.openSystemSettings()
    }

    private func setupWindows() {
        let sFrame = screen.frame
        // Convert local top-down viewport rect to AppKit global coordinates
        let vpAppKit = NSRect(
            x: sFrame.minX + CGFloat(viewportTopDown.minX),
            y: sFrame.maxY - CGFloat(viewportTopDown.maxY),
            width: CGFloat(viewportTopDown.width),
            height: CGFloat(viewportTopDown.height)
        )

        // 1. Click-through viewport frame window covering `screen`
        let bWin = FullScreenBorderPanel(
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
        let borderView = LongshotFrameOverlayView(
            frame: NSRect(origin: .zero, size: sFrame.size),
            viewportInView: NSRect(
                x: vpAppKit.minX - sFrame.minX,
                y: vpAppKit.minY - sFrame.minY,
                width: vpAppKit.width,
                height: vpAppKit.height
            )
        )
        bWin.contentView = borderView
        bWin.orderFrontRegardless()
        self.borderWindow = bWin

        // 2. Side live thumbnail preview window (right side if >=176pt space, else left side)
        let rightSpace = sFrame.maxX - vpAppKit.maxX
        let leftSpace = vpAppKit.minX - sFrame.minX
        let previewW: CGFloat = 156
        if rightSpace >= previewW + 20 || leftSpace >= previewW + 20 {
            let pWin = NSPanel(
                contentRect: NSRect(x: vpAppKit.minX, y: vpAppKit.minY, width: previewW, height: 200),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            pWin.hidesOnDeactivate = false
            pWin.isOpaque = false
            pWin.backgroundColor = .clear
            pWin.hasShadow = true
            pWin.level = .statusBar
            pWin.ignoresMouseEvents = true
            pWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            applyWindowTheme(to: pWin)
            pWin.contentView = NSHostingView(rootView: LongshotPreviewCard(controller: self))
            self.previewWindow = pWin
        }

        // 3. Control bar window below (or above / cleanly inside bottom of) viewport, always respecting Dock & menu bar
        let cWin = ControlBarPanel(
            contentRect: NSRect(x: vpAppKit.minX, y: vpAppKit.minY, width: 520, height: 42),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cWin.hidesOnDeactivate = false
        cWin.isOpaque = false
        cWin.backgroundColor = .clear
        cWin.hasShadow = true
        cWin.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        cWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        applyWindowTheme(to: cWin)
        cWin.contentView = FirstMouseHostingView(rootView: LongshotControlBarView(controller: self))
        self.controlWindow = cWin

        positionAuxiliaryWindows()
        previewWindow?.orderFrontRegardless()
        cWin.orderFrontRegardless()
    }

    private func positionAuxiliaryWindows() {
        let sFrame = screen.frame
        let vis = screen.visibleFrame
        let vpAppKit = NSRect(
            x: sFrame.minX + CGFloat(viewportTopDown.minX),
            y: sFrame.maxY - CGFloat(viewportTopDown.maxY),
            width: CGFloat(viewportTopDown.width),
            height: CGFloat(viewportTopDown.height)
        )

        if let pWin = previewWindow {
            let rightSpace = sFrame.maxX - vpAppKit.maxX
            let previewW: CGFloat = 156
            let previewH = min(max(200, vpAppKit.height), max(120, vis.height - 16))
            let previewX = (rightSpace >= previewW + 20)
                ? (vpAppKit.maxX + 12)
                : (vpAppKit.minX - previewW - 12)
            var pRect = NSRect(x: previewX, y: vpAppKit.minY, width: previewW, height: previewH)
            let minY = vis.minY + 8
            let maxY = max(minY, vis.maxY - previewH - 8)
            pRect.origin.y = min(max(pRect.origin.y, minY), maxY)
            pWin.setFrame(pRect, display: true)
        }

        if let cWin = controlWindow {
            let isEn = config.language.isEnglish
            let barW = min(max(isEn ? 536 : 496, vis.width - 24), isEn ? 584 : 544)
            let barH: CGFloat = 42
            let barX = max(vis.minX + 12, min(vis.maxX - barW - 12, vpAppKit.midX - barW * 0.5))
            let barY: CGFloat
            if vpAppKit.minY - barH - 10 >= vis.minY + 6 {
                barY = vpAppKit.minY - barH - 10
            } else if vpAppKit.maxY + 10 + barH <= vis.maxY - 6 {
                barY = vpAppKit.maxY + 10
            } else {
                barY = max(vis.minY + 14, vpAppKit.minY + 14)
            }
            cWin.setFrame(NSRect(x: barX, y: barY, width: barW, height: barH), display: true)
        }
    }

    var appLanguage: AppLanguage { config.language }

    private func applyWindowTheme(to win: NSWindow) {
        switch config.theme {
        case .follow: win.appearance = nil
        case .light: win.appearance = NSAppearance(named: .aqua)
        case .dark: win.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func installKeyMonitors() {
        // 1. Register Carbon session hotkeys so `Space`, `Enter`, `Esc`, `T`, `⌘S`, `⌘C`, `⌘Z` are reliably intercepted
        //    and consumed even when Chrome/Safari is focused (preventing browser PageDown / link click / typing leakage).
        let carbonSpecs: [(id: UInt32, keyCode: Int, modifiers: UInt32)] = [
            (101, kVK_Space, 0),
            (102, kVK_Return, 0),
            (103, kVK_Return, UInt32(optionKey)),
            (104, kVK_ANSI_KeypadEnter, 0),
            (105, kVK_ANSI_KeypadEnter, UInt32(optionKey)),
            (106, kVK_Escape, 0),
            (107, kVK_ANSI_S, UInt32(cmdKey)),
            (108, kVK_ANSI_S, UInt32(cmdKey | shiftKey)),
            (109, kVK_ANSI_S, UInt32(cmdKey | optionKey)),
            (110, kVK_ANSI_C, UInt32(cmdKey)),
            (111, kVK_ANSI_Z, UInt32(cmdKey)),
            (112, Int(UInt32(kVK_ANSI_T)), 0),
        ]
        let registeredIDs = GlobalHotkeyManager.shared?.registerTransientHotKeys(carbonSpecs) { [weak self] id in
            guard let self, !self.isStopped else { return }
            switch id {
            case 101: self.toggleAutoScroll()
            case 102, 104, 107: self.finishAndSave(forceDialog: false)
            case 103, 105, 108, 109: self.finishAndSave(forceDialog: true)
            case 106: self.cancel()
            case 110: self.finishAndCopy()
            case 111: self.undoLastSegment()
            case 112: self.finishAndOCR()
            default: break
            }
        } ?? []

        let handleKey: (NSEvent, Bool) -> Bool = { [weak self] ev, fromGlobalMonitor in
            guard let self, !self.isStopped else { return false }
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
            let anyMod = cmdOrCtrl || flags.contains(.option) || flags.contains(.shift)
            switch Int(ev.keyCode) {
            case kVK_Space where !anyMod:
                if fromGlobalMonitor && registeredIDs.contains(101) { return false }
                self.toggleAutoScroll()
                return true
            case kVK_Return:
                let opt = flags.contains(.option)
                if fromGlobalMonitor && registeredIDs.contains(opt ? 103 : 102) { return false }
                self.finishAndSave(forceDialog: opt)
                return true
            case kVK_ANSI_KeypadEnter:
                let opt = flags.contains(.option)
                if fromGlobalMonitor && registeredIDs.contains(opt ? 105 : 104) { return false }
                self.finishAndSave(forceDialog: opt)
                return true
            case kVK_Escape:
                if fromGlobalMonitor && registeredIDs.contains(106) { return false }
                self.cancel()
                return true
            case kVK_ANSI_Z where cmdOrCtrl:
                if fromGlobalMonitor && flags.contains(.command) && registeredIDs.contains(111) { return false }
                self.undoLastSegment()
                return true
            case kVK_ANSI_S where cmdOrCtrl:
                let forceDlg = flags.contains(.shift) || flags.contains(.option)
                let expectedID: UInt32 = flags.contains(.option) ? 109 : (flags.contains(.shift) ? 108 : 107)
                if fromGlobalMonitor && flags.contains(.command) && registeredIDs.contains(expectedID) { return false }
                self.finishAndSave(forceDialog: forceDlg)
                return true
            case kVK_ANSI_C where cmdOrCtrl:
                if fromGlobalMonitor && flags.contains(.command) && registeredIDs.contains(110) { return false }
                self.finishAndCopy()
                return true
            case kVK_ANSI_T where !anyMod && !fromGlobalMonitor:
                self.finishAndOCR()
                return true
            default:
                return false
            }
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { ev in
            Task { @MainActor in
                _ = handleKey(ev, true)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handleKey(ev, false) ? nil : ev
        }

        // 2. Automatically yield auto-scrolling if the user physically touches the trackpad or rolls a mouse wheel
        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
            let isSynthetic = (ev.cgEvent?.getIntegerValueField(.eventSourceUserData) == AccessibilityService.syntheticScrollEventTag)
            guard !isSynthetic else { return }
            let userTouchedTrackpad = (ev.phase == .began)
            let userRolledDiscreteWheel = (ev.phase == [] && ev.momentumPhase == [] && abs(ev.scrollingDeltaY) > 0.5)
            guard userTouchedTrackpad || userRolledDiscreteWheel else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isAutoScrolling else { return }
                self.pauseAutoScrolling()
            }
        }
    }

    private func startSessionLoop() {
        var ownWinIDs = Set<Int>()
        if let id = borderWindow?.windowNumber, id > 0 { ownWinIDs.insert(id) }
        if let id = previewWindow?.windowNumber, id > 0 { ownWinIDs.insert(id) }
        if let id = controlWindow?.windowNumber, id > 0 { ownWinIDs.insert(id) }

        let targetScreen = self.screen
        let targetRect = self.viewportTopDown

        captureLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isStopped else { break }

                if self.needsAccessibilityAuth && AccessibilityService.hasPermission() {
                    self.needsAccessibilityAuth = false
                    if self.autoStartRequested && self.segmentCount == 0 && !self.isAutoScrolling {
                        self.beginAutoScrolling(initialDelayMs: 120)
                    } else if !self.isAutoScrolling {
                        self.statusHint = ""
                    }
                }

                if self.isAutoScrolling {
                    if self.pendingInitialDelayMs > 0 {
                        let delayNs = self.pendingInitialDelayMs * 1_000_000
                        self.pendingInitialDelayMs = 0
                        try? await Task.sleep(nanoseconds: delayNs)
                        guard !Task.isCancelled, self.isAutoScrolling else { continue }
                    }

                    if self.pendingInitialWarp {
                        self.pendingInitialWarp = false
                        AccessibilityService.moveCursorIntoViewportIfNeeded(
                            screen: targetScreen,
                            viewportTopDown: targetRect,
                            avoidAppKitRect: self.controlWindow?.frame
                        )
                        try? await Task.sleep(nanoseconds: 55_000_000)
                        guard !Task.isCancelled, self.isAutoScrolling else { continue }
                    }

                    // Hold scrolling steady while the user hovers over the control bar to click Pause / Finish / Save
                    if let cWin = self.controlWindow, cWin.frame.contains(NSEvent.mouseLocation) {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        continue
                    }

                    // Retry the same viewport until it aligns; another scroll would destroy the overlap.
                    if self.pendingSettleRecapture {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled, self.isAutoScrolling else { continue }
                        let retryFrame = await self.captureFrame(ownWinIDs)
                        guard !Task.isCancelled, !self.isStopped else { break }
                        guard self.isAutoScrolling else { continue }
                        self.handleAutoScrollFrame(retryFrame, wasSettleRetry: true)
                        continue
                    }

                    // Full-page stepping:
                    // - Step 0 (`segmentCount == 0`, before fixed header/footer height is measured): scroll ~58% of window height
                    //   so even tall browser toolbars + sticky site headers leave >=20% clean overlap to lock exact seams.
                    // - Step 1+ (`segmentCount >= 1`): deduct exact `headerHeight + footerHeight` and advance ~78%–85% of the
                    //   scrollable body per jump (~1 full screen per step, keeping 15%–22% seam overlap for pixel-exact stitching).
                    let fixedHeaderFooterPt: Double
                    if let c = self.canvas, (self.segmentCount > 0 || c.headerHeight > 0 || c.footerHeight > 0) {
                        fixedHeaderFooterPt = Double(c.headerHeight + c.footerHeight) / self.backingScale
                    } else {
                        fixedHeaderFooterPt = 0
                    }
                    let scrollableBodyPt = max(64.0, targetRect.height - fixedHeaderFooterPt)
                    let rawFraction = self.scrollSpeed.viewportStepFraction * self.adaptiveScale
                    let effectiveFraction = (self.segmentCount == 0 && (self.canvas?.pendingUndoneRowGap ?? 0) == 0)
                        ? min(0.58, rawFraction)
                        : min(0.86, rawFraction)
                    let minSeamOverlapPt = max(48.0, scrollableBodyPt * 0.14)
                    let maxSafeStepPt = max(36.0, scrollableBodyPt - minSeamOverlapPt)
                    let rawStepPt = max(36, Int(min(maxSafeStepPt, scrollableBodyPt * effectiveFraction).rounded()))
                    let stepRows = max(9, Int((Double(rawStepPt) * self.backingScale).rounded()))
                    let undoneGap = self.canvas?.pendingUndoneRowGap ?? 0
                    let totalStepPt: Int
                    if undoneGap > 0 {
                        let adjustedRows = max(8, stepRows - min(stepRows - 8, undoneGap))
                        totalStepPt = max(4, Int((Double(adjustedRows) / self.backingScale).rounded()))
                    } else {
                        totalStepPt = rawStepPt
                    }

                    let tickCount = max(1, min(totalStepPt, max(3, Int(ceil(Double(totalStepPt) / 220.0)))))
                    let baseTick = totalStepPt / tickCount
                    let remTicks = totalStepPt % tickCount
                    let scrollAnchor = AccessibilityService.globalCGPoint(
                        on: targetScreen,
                        localTopDownPoint: ASPoint(
                            targetRect.midX,
                            targetRect.minY + targetRect.height * 0.46
                        )
                    )

                    for t in 0..<tickCount {
                        guard !Task.isCancelled, self.isAutoScrolling else { break }
                        let delta = baseTick + (t < remTicks ? 1 : 0)
                        if delta > 0 {
                            AccessibilityService.postPixelScrollDown(at: scrollAnchor, deltaPointsDown: delta)
                        }
                        if t + 1 < tickCount {
                            try? await Task.sleep(nanoseconds: 6_000_000)
                        }
                    }

                    guard !Task.isCancelled, self.isAutoScrolling else { continue }
                    try? await Task.sleep(nanoseconds: self.scrollSpeed.settleMilliseconds * 1_000_000)
                    guard !Task.isCancelled, self.isAutoScrolling else { continue }

                    let frame = await self.captureFrame(ownWinIDs)
                    guard !Task.isCancelled, !self.isStopped else { break }
                    guard self.isAutoScrolling else { continue }
                    self.handleAutoScrollFrame(frame, wasSettleRetry: false)
                } else {
                    try? await Task.sleep(nanoseconds: 115_000_000)
                    guard !Task.isCancelled, !self.isAutoScrolling else { continue }
                    let frame = await self.captureFrame(ownWinIDs)
                    guard !Task.isCancelled, !self.isStopped else { break }
                    guard !self.isAutoScrolling, let frame else { continue }
                    _ = self.processFrame(frame, fromAutoScroll: false)
                }
            }
        }
    }

    func handleAutoScrollFrame(_ frame: PixelBufferRGBA?, wasSettleRetry: Bool) {
        guard !isStopped else { return }
        let step = frame.map { processFrame($0, fromAutoScroll: true) } ?? .failed
        switch step {
        case .appended:
            consecutiveStillCount = 0
            stillSince = nil
            consecutiveFailureCount = 0
            reachedBottom = false
            pendingSettleRecapture = false
            goodStepStreak += 1
            if goodStepStreak >= 2 {
                adaptiveScale = 1.0
            }
            statusHint = ""

        case .still:
            consecutiveStillCount += 1
            consecutiveFailureCount = 0
            let now = ProcessInfo.processInfo.systemUptime
            if stillSince == nil { stillSince = now }
            pendingSettleRecapture = !wasSettleRetry
            // A stale compositor frame or a short lazy-load pause is not proof of the bottom.
            if consecutiveStillCount >= 6, now - (stillSince ?? now) >= 1.5 {
                isAutoScrolling = false
                pendingSettleRecapture = false
                reachedBottom = segmentCount > 0
                statusHint = reachedBottom
                    ? L10n.tr("已到底", "Reached bottom", in: config.language)
                    : L10n.tr("未检测到滚动，请将鼠标移到页面内容区", "No scrolling detected; move the pointer into the page", in: config.language)
            }

        case .failed:
            goodStepStreak = 0
            consecutiveStillCount = 0
            stillSince = nil
            consecutiveFailureCount += 1
            pendingSettleRecapture = true
            adaptiveScale = max(0.45, adaptiveScale * 0.65)
            statusHint = L10n.tr("等待页面稳定", "Waiting for the page to settle", in: config.language)
            if consecutiveFailureCount >= 8 {
                pauseAutoScrolling(customHint: L10n.tr(
                    "拼接已暂停，请缓慢回滚后继续",
                    "Stitching paused; scroll back slowly to restore overlap", in: config.language
                ))
            }

        case .limitReached:
            isAutoScrolling = false
            pendingSettleRecapture = false
            statusHint = L10n.tr("已达上限", "Height limit reached", in: config.language)
        }
    }

    @discardableResult
    private func processFrame(_ frame: PixelBufferRGBA, fromAutoScroll: Bool) -> LongshotStepResult {
        guard let canvas else { return .still }
        let step = canvas.push(frame)
        switch step {
        case .appended, .limitReached:
            pendingSettleRecapture = false
            pixelHeight = canvas.totalHeight
            segmentCount = canvas.segmentCount
            canUndo = canvas.canUndo
            reachedBottom = false
            if !fromAutoScroll {
                statusHint = step == .limitReached
                    ? L10n.tr("已达上限", "Height limit reached", in: config.language) : ""
            }
            thumbnailImage = canvas.makeThumbnail(maxWidth: 160, maxHeight: 420)
        case .still:
            if !fromAutoScroll { pendingSettleRecapture = false }
            break
        case .failed:
            pendingSettleRecapture = true
            if !fromAutoScroll {
                statusHint = L10n.tr("滚动过快", "Scrolling too fast", in: config.language)
            }
        }
        return step
    }

    public func undoLastSegment() {
        if isAutoScrolling {
            isAutoScrolling = false
        }
        guard let canvas, canvas.undoLast() else { return }
        reachedBottom = false
        pixelHeight = canvas.totalHeight
        segmentCount = canvas.segmentCount
        canUndo = canvas.canUndo
        thumbnailImage = canvas.makeThumbnail(maxWidth: 160, maxHeight: 420)
        statusHint = ""
    }

    private func currentOwnWindowIDs() -> Set<Int> {
        var ids = Set<Int>()
        if let id = borderWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = previewWindow?.windowNumber, id > 0 { ids.insert(id) }
        if let id = controlWindow?.windowNumber, id > 0 { ids.insert(id) }
        return ids
    }

    private func exportCurrentCanvasCGImage() -> CGImage? {
        if let cg = canvas?.exportBuffer()?.makeCGImage() {
            return cg
        }
        return initialFallbackCrop.makeCGImage()
    }

    private func finalizeSessionAndExport(completion: @escaping (CGImage) -> Void) {
        guard !isFinalizing else { return }
        isFinalizing = true
        let hadLiveWindows = (borderWindow != nil || controlWindow != nil)
        let skipFinalCapture = (canvas?.hasUndoneSinceLastAppend == true)
        let ownIDs = currentOwnWindowIDs()

        // Hide UI & unregister transient Carbon hotkeys in 0ms for instant user feedback
        stopAndCleanup()

        guard hadLiveWindows && !skipFinalCapture else {
            if let cg = exportCurrentCanvasCGImage() {
                completion(cg)
            } else {
                onCancel?()
            }
            return
        }

        // ScreenCaptureKit may not return promptly. Release the session using the accepted canvas
        // after a bounded wait, and ignore any late capture instead of exporting twice.
        pendingExport = completion
        let capture = captureFrame
        finalCaptureTask = Task { @MainActor [weak self] in
            let frame = await capture(ownIDs)
            guard !Task.isCancelled else { return }
            self?.completeExport(finalFrame: frame)
        }
        exportDeadlineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.completeExport(finalFrame: nil)
        }
    }

    private func completeExport(finalFrame: PixelBufferRGBA?) {
        guard let completion = pendingExport else { return }
        pendingExport = nil
        finalCaptureTask?.cancel()
        exportDeadlineTask?.cancel()
        finalCaptureTask = nil
        exportDeadlineTask = nil
        if let finalFrame {
            _ = processFrame(finalFrame, fromAutoScroll: false)
        }
        if let cg = exportCurrentCanvasCGImage() {
            completion(cg)
        } else {
            onCancel?()
        }
    }

    public func finishAndCopy() {
        let scale = backingScale
        finalizeSessionAndExport { [weak self] cg in
            self?.onFinishCopy?(cg, scale)
        }
    }

    public func finishAndSave(forceDialog: Bool = false) {
        let scale = backingScale
        finalizeSessionAndExport { [weak self] cg in
            self?.onFinishSave?(cg, scale, forceDialog)
        }
    }

    public func finishAndAnnotate() {
        let scale = backingScale
        let scr = screen
        finalizeSessionAndExport { [weak self] cg in
            self?.onFinishEdit?(cg, scale, scr)
        }
    }

    public func finishAndOCR() {
        finalizeSessionAndExport { [weak self] cg in
            self?.onFinishOCR?(cg)
        }
    }

    public func cancel() {
        guard !isFinalizing else { return }
        isFinalizing = true
        stopAndCleanup()
        onCancel?()
    }
}

private final class LongshotFrameOverlayView: NSView {
    let viewportInView: NSRect

    init(frame: NSRect, viewportInView: NSRect) {
        self.viewportInView = viewportInView
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Subtle outside dim while leaving viewport 100% clear
        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRect(viewportInView)
        ctx.addPath(path)
        ctx.clip(using: .evenOdd)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
        ctx.fill(bounds)
        ctx.restoreGState()

        // Crisp dual-contrast neutral border outside viewport (legible on both dark & light pages)
        let outerRim = viewportInView.insetBy(dx: -2.0, dy: -2.0)
        ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.72))
        ctx.setLineWidth(2.0)
        ctx.stroke(outerRim)

        let innerRim = viewportInView.insetBy(dx: -0.75, dy: -0.75)
        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
        ctx.setLineWidth(1.5)
        ctx.stroke(innerRim)
    }
}

private struct LongshotPreviewCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: LongshotSessionController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        ZStack {
            if let cg = controller.thumbnailImage {
                Image(decorative: cg, scale: 1.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(p.cardBorder, lineWidth: 1)
                    )
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(p.cardBg.opacity(0.97))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(p.cardBorder, lineWidth: 1)
        )
    }
}

private struct LongshotBarPillStyle: ButtonStyle {
    var role: Role = .secondary
    @Environment(\.isEnabled) private var isEnabled

    enum Role {
        case secondary
        case activeThumb
        case warning
        case primary
    }

    func makeBody(configuration: Configuration) -> some View {
        InnerBarPill(configuration: configuration, role: role, isEnabled: isEnabled)
    }

    private struct InnerBarPill: View {
        @Environment(\.colorScheme) private var colorScheme
        let configuration: Configuration
        let role: Role
        let isEnabled: Bool
        @State private var isHovered = false

        var body: some View {
            let p = MagpiePalette(colorScheme: colorScheme)
            let bg: Color = {
                switch role {
                case .primary:
                    return p.solidBtnBg.opacity(configuration.isPressed ? 0.82 : (isHovered ? 0.90 : 1.0))
                case .activeThumb:
                    return p.segmentedThumb
                case .warning:
                    return p.statusWarn.opacity(configuration.isPressed ? 0.24 : 0.14)
                case .secondary:
                    return isHovered ? p.navActivePill : p.segmentedTrack
                }
            }()
            let fg: Color = {
                switch role {
                case .primary:
                    return p.solidBtnFg
                case .activeThumb, .secondary:
                    return p.inkPrimary
                case .warning:
                    return p.statusWarn
                }
            }()

            configuration.label
                .font(.system(size: 11.5, weight: role == .primary || role == .activeThumb ? .semibold : .medium))
                .foregroundStyle(fg)
                .padding(.horizontal, 8.5)
                .frame(height: 25)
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

struct LongshotControlBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var controller: LongshotSessionController

    private func statusDotColor(palette p: MagpiePalette) -> Color {
        if controller.needsAccessibilityAuth {
            return p.statusWarn
        }
        if controller.isAutoScrolling {
            return p.statusOk
        }
        return p.inkSecondary
    }

    private var autoScrollButtonLabel: String {
        let l = controller.appLanguage
        if controller.isAutoScrolling {
            return L10n.tr("暂停", "Pause", in: l)
        }
        if controller.segmentCount > 0 && !controller.reachedBottom {
            return L10n.tr("继续", "Resume", in: l)
        }
        return L10n.tr("自动翻页", "Auto-Scroll", in: l)
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let l = controller.appLanguage

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor(palette: p))
                    .frame(width: 6.5, height: 6.5)
                Text("\(controller.pixelWidth) × \(controller.pixelHeight)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(p.inkMono)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if !controller.statusHint.isEmpty {
                    Text(controller.statusHint)
                        .font(.system(size: 11))
                        .foregroundStyle(p.inkSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            Spacer(minLength: 8)

            if controller.needsAccessibilityAuth {
                Button(L10n.tr("授权", "Grant", in: l)) {
                    controller.openAccessibilityAuthorization()
                }
                .buttonStyle(LongshotBarPillStyle(role: .warning))
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("打开辅助功能权限设置", "Open Accessibility Settings", in: l))
            }

            Button {
                controller.toggleAutoScroll()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.isAutoScrolling ? "pause.fill" : "play.fill")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(autoScrollButtonLabel)
                        .lineLimit(1)
                }
            }
            .buttonStyle(LongshotBarPillStyle(role: controller.isAutoScrolling ? .activeThumb : .secondary))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("自动翻页 / 暂停 (Space)", "Auto-Scroll / Pause (Space)", in: l))

            Button {
                controller.cycleScrollSpeed()
            } label: {
                Text(controller.scrollSpeed.title(in: l))
                    .lineLimit(1)
                    .frame(minWidth: 24)
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr(
                "翻页速度：\(controller.scrollSpeed.title(in: l))（点击切换）",
                "Scroll speed: \(controller.scrollSpeed.title(in: l)) (click to cycle)",
                in: l
            ))

            Rectangle()
                .fill(p.cardBorder)
                .frame(width: 1, height: 15)
                .padding(.horizontal, 1)

            Button {
                controller.undoLastSegment()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(LongshotBarPillStyle())
            .disabled(!controller.canUndo)
            .help(L10n.tr("撤销上一段 (⌘Z)", "Undo last segment (⌘Z)", in: l))

            Button("OCR") {
                controller.finishAndOCR()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("识字 (T)", "Extract Text (T)", in: l))

            Button(L10n.tr("标注", "Annotate", in: l)) {
                controller.finishAndAnnotate()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("标注", "Annotate", in: l))

            Button(L10n.tr("复制", "Copy", in: l)) {
                controller.finishAndCopy()
            }
            .buttonStyle(LongshotBarPillStyle())
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("仅复制到剪贴板 (⌘C)", "Copy to Clipboard (⌘C)", in: l))

            Button {
                let forceDialog = NSEvent.modifierFlags.contains(.option)
                controller.finishAndSave(forceDialog: forceDialog)
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text(L10n.tr("保存", "Save", in: l))
                        .lineLimit(1)
                }
            }
            .buttonStyle(LongshotBarPillStyle(role: .primary))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr(
                "保存到默认位置并复制（Enter / ⌘S，按住 ⌥ 另存为）",
                "Save to default folder & copy (Enter / ⌘S, hold ⌥ for Save As)",
                in: l
            ))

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
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
