import AppKit
import Carbon
import UniformTypeIdentifiers
import VisionKit
import AirSnipCore

@MainActor
public final class PinManager: ObservableObject {
    @Published public private(set) var windows: [PinWindowController] = []
    public var onRequestAnnotatePin: ((PinWindowController) -> Void)?
    public var onRequestOCRPin: ((PinWindowController) -> Void)?
    public var onRequestTranslatePin: ((PinWindowController) -> Void)?
    public var getConfig: (() -> AirSnipConfig)?
    public var updateConfig: (((inout AirSnipConfig) -> Void) -> Void)?

    public init() {}

    public var count: Int { windows.count }
    public var hasClickThroughPins: Bool { windows.contains { $0.isClickThrough } }

    public func createPin(
        cgImage: CGImage,
        backingScale: Double,
        preferredScreenOriginAppKit: CGPoint?,
        config: AirSnipConfig
    ) {
        if windows.count >= config.pinMaxCount {
            ToastHUD.show(L10n.tr("已达上限（\(config.pinMaxCount) 张）", "Pin limit reached (\(config.pinMaxCount))", in: config.language))
            return
        }
        let pointW = max(32.0, Double(cgImage.width) / max(1.0, backingScale))
        let pointH = max(32.0, Double(cgImage.height) / max(1.0, backingScale))
        let size = NSSize(width: pointW, height: pointH)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin: NSPoint
        if config.pinPosition == .original, let pref = preferredScreenOriginAppKit {
            origin = pref
        } else {
            let cascade = CGFloat(windows.count % 6) * 18.0
            origin = NSPoint(
                x: vis.midX - size.width * 0.5 + cascade,
                y: vis.midY - size.height * 0.5 - cascade
            )
        }

        let controller = PinWindowController(
            cgImage: cgImage,
            baseSize: size,
            backingScale: backingScale,
            origin: origin,
            showBorder: config.pinBorder,
            manager: self
        )
        windows.append(controller)
        controller.show()
    }

    public func remove(_ pin: PinWindowController) {
        pin.teardownResources()
        pin.window.ignoresMouseEvents = true
        pin.window.orderOut(nil)
        pin.window.contentView = nil
        pin.window.close()
        windows.removeAll { $0 === pin }
        MemoryReclaimer.schedule()
    }

    public func closeAll() {
        for pin in windows {
            pin.teardownResources()
            pin.window.ignoresMouseEvents = true
            pin.window.orderOut(nil)
            pin.window.contentView = nil
            pin.window.close()
        }
        windows.removeAll()
        MemoryReclaimer.schedule()
    }

    public func restoreAllClickThrough() {
        for w in windows where w.isClickThrough {
            w.setClickThrough(false)
        }
        ToastHUD.show(L10n.tr("已恢复贴图交互", "Click-through disabled"))
    }

    public func toggleAllBorders() {
        let target = !(windows.first?.showBorder ?? true)
        for w in windows {
            w.setShowBorder(target)
        }
        updateConfig? { $0.pinBorder = target }
        ToastHUD.show(target ? L10n.tr("边框已开启", "Pin borders shown") : L10n.tr("边框已隐藏", "Pin borders hidden"))
    }
}

private final class PinPanel: NSPanel {
    weak var pinController: PinWindowController?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           !(firstResponder is NSText),
           let pinController,
           pinController.handlePanelKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        if !(firstResponder is NSText),
           let pinController,
           pinController.handlePanelKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        pinController?.handleEscapeAction()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c",
           let pinController {
            if pinController.copyLiveTextSelectionIfActive() {
                return true
            }
            pinController.copyToClipboard()
            return true
        }
        if flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "s",
           let pinController {
            pinController.savePin(forceDialog: flags.contains(.shift) || flags.contains(.option))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
public final class PinWindowController: NSObject {
    public let window: NSPanel
    public private(set) var cgImage: CGImage
    public private(set) var baseSize: NSSize
    public let backingScale: Double
    public private(set) var zoomScale: CGFloat = 1.0
    public private(set) var opacity: CGFloat = 1.0
    public private(set) var showBorder: Bool
    public private(set) var isClickThrough: Bool = false
    public private(set) var isClosed: Bool = false

    private weak var manager: PinManager?
    private let contentView: PinCanvasView

    public init(
        cgImage: CGImage,
        baseSize: NSSize,
        backingScale: Double,
        origin: NSPoint,
        showBorder: Bool,
        manager: PinManager
    ) {
        self.cgImage = cgImage
        self.baseSize = baseSize
        self.backingScale = backingScale
        self.showBorder = showBorder
        self.manager = manager

        let rect = NSRect(origin: origin, size: baseSize)
        let panel = PinPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false

        self.contentView = PinCanvasView(frame: NSRect(origin: .zero, size: baseSize))
        self.window = panel
        super.init()

        panel.pinController = self
        contentView.owner = self
        panel.contentView = contentView
        contentView.reloadImage(cgImage, logicalSize: baseSize)
    }

    public func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
    }

    public func teardownResources() {
        isClosed = true
        contentView.teardownLiveText()
        contentView.owner = nil
        (window as? PinPanel)?.pinController = nil
    }

    public func updateImage(_ newImage: CGImage) {
        self.cgImage = newImage
        self.baseSize = NSSize(
            width: max(32.0, Double(newImage.width) / max(1.0, backingScale)),
            height: max(32.0, Double(newImage.height) / max(1.0, backingScale))
        )
        let scaledSize = NSSize(
            width: max(16.0, round(baseSize.width * zoomScale)),
            height: max(16.0, round(baseSize.height * zoomScale))
        )
        var frame = window.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = scaledSize
        frame.origin = NSPoint(
            x: round(center.x - scaledSize.width * 0.5),
            y: round(center.y - scaledSize.height * 0.5)
        )
        window.setFrame(frame, display: true)
        contentView.frame = NSRect(origin: .zero, size: scaledSize)
        contentView.reloadImage(newImage, logicalSize: baseSize)
    }

    public func setShowBorder(_ on: Bool) {
        showBorder = on
        contentView.refreshChromeOnly()
    }

    public func setClickThrough(_ on: Bool) {
        isClickThrough = on
        window.ignoresMouseEvents = on
        window.alphaValue = on ? min(opacity, 0.82) : opacity
        contentView.setLiveTextSuspended(on)
        if on {
            ToastHUD.show(L10n.tr("已开启穿透（菜单栏可恢复）", "Click-through enabled (restore from menu bar)"))
        }
    }

    public func adjustZoom(delta: CGFloat, anchorInWindow: NSPoint, isPrecise: Bool = false) {
        let clampedDelta = max(-24.0, min(24.0, delta))
        let factor: CGFloat = isPrecise
            ? exp(clampedDelta * 0.012)
            : (clampedDelta > 0 ? 1.08 : 0.925)
        let newScale = max(0.2, min(4.0, zoomScale * factor))
        guard abs(newScale - zoomScale) > 0.001 else { return }

        let oldFrame = window.frame
        let relX = anchorInWindow.x / max(1, oldFrame.width)
        let relY = anchorInWindow.y / max(1, oldFrame.height)

        zoomScale = newScale
        let newW = round(baseSize.width * zoomScale)
        let newH = round(baseSize.height * zoomScale)
        let screenAnchorX = oldFrame.minX + anchorInWindow.x
        let screenAnchorY = oldFrame.minY + anchorInWindow.y
        let newOrigin = NSPoint(x: screenAnchorX - newW * relX, y: screenAnchorY - newH * relY)

        window.setFrame(NSRect(origin: newOrigin, size: NSSize(width: newW, height: newH)), display: true)
        contentView.frame = NSRect(x: 0, y: 0, width: newW, height: newH)
        contentView.showBadgeTemporarily("\(Int((zoomScale * 100).rounded()))%")
        contentView.refreshChromeOnly()
    }

    public func adjustOpacity(delta: CGFloat, isPrecise: Bool = false) {
        let step: CGFloat = isPrecise
            ? max(-0.08, min(0.08, delta * 0.004))
            : (delta > 0 ? 0.06 : -0.06)
        opacity = max(0.15, min(1.0, opacity + step))
        window.alphaValue = opacity
        let pct = Int((opacity * 100).rounded())
        contentView.showBadgeTemporarily(L10n.tr("透明度 \(pct)%", "Opacity \(pct)%"))
    }

    public func resetTransform() {
        zoomScale = 1.0
        opacity = 1.0
        window.alphaValue = isClickThrough ? 0.82 : 1.0
        var f = window.frame
        let center = NSPoint(x: f.midX, y: f.midY)
        f.size = baseSize
        f.origin = NSPoint(
            x: round(center.x - baseSize.width * 0.5),
            y: round(center.y - baseSize.height * 0.5)
        )
        window.setFrame(f, display: true)
        contentView.frame = NSRect(origin: .zero, size: baseSize)
        contentView.refreshChrome()
    }

    public func requestInlineAnnotate() {
        manager?.onRequestAnnotatePin?(self)
    }

    public func requestOCR() {
        manager?.onRequestOCRPin?(self)
    }

    public func requestTranslate() {
        manager?.onRequestTranslatePin?(self)
    }

    public func handleEscapeAction() {
        if contentView.clearLiveTextSelectionIfActive() {
            window.makeFirstResponder(contentView)
            return
        }
        closeSelf()
    }

    @discardableResult
    func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        let anyMod = cmdOrCtrl || flags.contains(.option) || flags.contains(.shift)

        if cmdOrCtrl, Int(event.keyCode) == kVK_ANSI_C {
            if !copyLiveTextSelectionIfActive() {
                copyToClipboard()
            }
            return true
        }
        if cmdOrCtrl, Int(event.keyCode) == kVK_ANSI_S {
            savePin(forceDialog: flags.contains(.shift) || flags.contains(.option))
            return true
        }

        switch Int(event.keyCode) {
        case kVK_Escape:
            handleEscapeAction()
            return true
        case kVK_Space where !anyMod:
            requestInlineAnnotate()
            return true
        case kVK_ANSI_T where !anyMod:
            requestOCR()
            return true
        case kVK_ANSI_T where flags == .option:
            requestTranslate()
            return true
        case kVK_LeftArrow where !cmdOrCtrl && !flags.contains(.option):
            let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x - step, y: window.frame.origin.y))
            return true
        case kVK_RightArrow where !cmdOrCtrl && !flags.contains(.option):
            let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x + step, y: window.frame.origin.y))
            return true
        case kVK_UpArrow where !cmdOrCtrl && !flags.contains(.option):
            let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x, y: window.frame.origin.y + step))
            return true
        case kVK_DownArrow where !cmdOrCtrl && !flags.contains(.option):
            let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x, y: window.frame.origin.y - step))
            return true
        default:
            return false
        }
    }

    @discardableResult
    public func copyLiveTextSelectionIfActive() -> Bool {
        guard let selected = contentView.activeLiveTextSelection, !selected.isEmpty else {
            return false
        }
        OutputService.copyStringToClipboard(selected)
        ToastHUD.show(L10n.tr("已复制选中文字", "Copied selected text"))
        return true
    }

    public func copyToClipboard() {
        let cfg = manager?.getConfig?()
        OutputService.copyImageToClipboard(cgImage, backingScale: backingScale, config: cfg) { _ in
            ToastHUD.show(L10n.tr("已复制", "Copied"))
        }
    }

    public func currentConfig() -> AirSnipConfig {
        manager?.getConfig?() ?? AirSnipConfig()
    }

    public func savePin(forceDialog: Bool = false) {
        guard var cfg = manager?.getConfig?() else { return }
        let showToast = cfg.showCompletionToast
        if OutputService.saveImage(
            for: cgImage,
            backingScale: backingScale,
            config: &cfg,
            forceDialog: forceDialog,
            parentWindow: window
        ) != nil {
            let finalCfg = cfg
            manager?.updateConfig? { current in
                current.lastSaveFormat = finalCfg.lastSaveFormat
                current.smartPngCompression = finalCfg.smartPngCompression
                current.pngCompressionQuality = finalCfg.pngCompressionQuality
                current.lastSaveDirectory = finalCfg.lastSaveDirectory
            }
            if showToast {
                ToastHUD.show(L10n.tr("已保存", "Saved"))
            }
        }
    }

    public func closeSelf() {
        manager?.remove(self)
    }

    public func closeAllPins() {
        manager?.closeAll()
    }
}

/// Non-interactive chrome layer rendered above VisionKit's Live Text overlay so the pin border
/// and zoom/opacity badge always stay crisp and unobstructed.
@MainActor
private final class PinChromeOverlayView: NSView {
    weak var owner: PinWindowController?
    var badgeText: String?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r: CGFloat = 6.5

        if owner.showBorder {
            let outerRect = bounds.insetBy(dx: 0.65, dy: 0.65)
            let outerPath = CGPath(roundedRect: outerRect, cornerWidth: max(1, r - 0.65), cornerHeight: max(1, r - 0.65), transform: nil)
            ctx.addPath(outerPath)
            ctx.setStrokeColor(CGColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 0.72))
            ctx.setLineWidth(1.3)
            ctx.strokePath()

            let innerRect = bounds.insetBy(dx: 1.55, dy: 1.55)
            let innerPath = CGPath(roundedRect: innerRect, cornerWidth: max(1, r - 1.55), cornerHeight: max(1, r - 1.55), transform: nil)
            ctx.addPath(innerPath)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85))
            ctx.setLineWidth(0.8)
            ctx.strokePath()
        } else {
            let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let borderPath = CGPath(roundedRect: insetRect, cornerWidth: max(1, r - 0.5), cornerHeight: max(1, r - 0.5), transform: nil)
            ctx.addPath(borderPath)
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
            ctx.setLineWidth(0.8)
            ctx.strokePath()
        }

        if let badge = badgeText {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            let fg = isDark
                ? NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1)
                : NSColor(srgbRed: 0.094, green: 0.094, blue: 0.106, alpha: 1)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
            let sz = (badge as NSString).size(withAttributes: attrs)
            let pill = NSRect(x: 9, y: bounds.height - sz.height - 15, width: sz.width + 16, height: sz.height + 7)
            let path = NSBezierPath(roundedRect: pill, xRadius: 6.0, yRadius: 6.0)
            (isDark ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 0.96) : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)).setFill()
            path.fill()
            (isDark ? NSColor(srgbRed: 0.22, green: 0.22, blue: 0.26, alpha: 1) : NSColor(srgbRed: 0.86, green: 0.86, blue: 0.89, alpha: 1)).setStroke()
            path.lineWidth = 1.0
            path.stroke()
            (badge as NSString).draw(at: NSPoint(x: pill.minX + 8, y: pill.minY + 3.5), withAttributes: attrs)
        }
    }
}

private final class PinFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    private let cgImage: CGImage
    private let backingScale: Double
    private let fileName: String
    private let smartCompress: Bool
    private let quality: PngCompressionQualityPreset
    private let workQueue = OperationQueue()

    init(
        cgImage: CGImage,
        backingScale: Double,
        fileName: String,
        smartCompress: Bool,
        quality: PngCompressionQualityPreset
    ) {
        self.cgImage = cgImage
        self.backingScale = backingScale
        self.fileName = fileName
        self.smartCompress = smartCompress
        self.quality = quality
        super.init()
        workQueue.maxConcurrentOperationCount = 1
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        fileName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        workQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            let raw = try ImageEncoder.encode(cgImage, format: .png, scale: max(1.0, backingScale))
            if smartCompress {
                let compressed = PngSmartCompressor.compress(raw, quality: quality, mode: .fastQuantizeOnly)
                try compressed.data.write(to: url)
            } else {
                try raw.write(to: url)
            }
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

@MainActor
private final class PinCanvasView: NSView, ImageAnalysisOverlayViewDelegate, NSDraggingSource {
    weak var owner: PinWindowController? {
        didSet { chromeView.owner = owner }
    }

    private let trackingImageView = NSImageView()
    private let chromeView = PinChromeOverlayView()
    private var liveTextOverlay: ImageAnalysisOverlayView?
    private var liveTextTask: Task<Void, Never>?
    private var liveTextSuspended = false
    private var filePromiseDelegate: PinFilePromiseDelegate?

    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?
    private var pendingCommandDragEvent: NSEvent?
    private var didStartFileDrag = false
    private var didDragWindow = false
    private var hadLiveSelectionOnMouseDown = false
    private var badgeClearTask: Task<Void, Never>?

    override var acceptsFirstResponder: Bool { true }

    var hasActiveLiveTextSelection: Bool {
        guard let overlay = liveTextOverlay, !overlay.isHidden else { return false }
        return overlay.hasActiveTextSelection
    }

    var activeLiveTextSelection: String? {
        guard let overlay = liveTextOverlay, !overlay.isHidden, overlay.hasActiveTextSelection else { return nil }
        let selected = overlay.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return selected.isEmpty ? nil : overlay.selectedText
    }

    @discardableResult
    func clearLiveTextSelectionIfActive() -> Bool {
        guard let overlay = liveTextOverlay, !overlay.isHidden, overlay.hasActiveTextSelection else {
            return false
        }
        overlay.resetSelection()
        return true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6.5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        trackingImageView.frame = bounds
        trackingImageView.autoresizingMask = [.width, .height]
        trackingImageView.imageScaling = .scaleAxesIndependently
        trackingImageView.imageAlignment = .alignCenter
        trackingImageView.isEditable = false
        trackingImageView.allowsCutCopyPaste = false
        trackingImageView.alphaValue = 0.0
        addSubview(trackingImageView)

        chromeView.frame = bounds
        chromeView.autoresizingMask = [.width, .height]
        addSubview(chromeView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        liveTextOverlay?.setContentsRectNeedsUpdate()
        chromeView.needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPt = superview != nil ? convert(point, from: superview) : point
        guard bounds.contains(localPt) else { return nil }
        let mods = NSEvent.modifierFlags
        // Command-drag exports PNG via NSFilePromiseProvider; Option-drag always moves the pin window even over dense text.
        if mods.contains(.command) || mods.contains(.option) || liveTextSuspended {
            return self
        }
        if let overlay = liveTextOverlay, !overlay.isHidden {
            let overlayPt = overlay.convert(localPt, from: self)
            let overInteractiveText = overlay.hasInteractiveItem(at: overlayPt)
                || overlay.hasText(at: overlayPt)
                || overlay.hasDataDetector(at: overlayPt)
            if !overInteractiveText {
                return self
            }
        }
        return super.hitTest(point)
    }

    func reloadImage(_ cgImage: CGImage, logicalSize: NSSize) {
        filePromiseDelegate = nil
        layer?.contentsGravity = .resize
        layer?.contents = cgImage
        trackingImageView.image = NSImage(cgImage: cgImage, size: logicalSize)
        chromeView.needsDisplay = true
        scheduleLiveTextAnalysis(for: cgImage)
    }

    func refreshChrome() {
        chromeView.needsDisplay = true
    }

    func refreshChromeOnly() {
        chromeView.needsDisplay = true
    }

    func setLiveTextSuspended(_ suspended: Bool) {
        liveTextSuspended = suspended
        liveTextOverlay?.isHidden = suspended
    }

    func teardownLiveText() {
        liveTextTask?.cancel()
        liveTextTask = nil
        badgeClearTask?.cancel()
        badgeClearTask = nil
        filePromiseDelegate = nil
        liveTextOverlay?.analysis = nil
        liveTextOverlay?.removeFromSuperview()
        liveTextOverlay = nil
        trackingImageView.image = nil
        layer?.contents = nil
    }

    private func scheduleLiveTextAnalysis(for cgImage: CGImage) {
        liveTextTask?.cancel()
        liveTextOverlay?.analysis = nil
        liveTextOverlay?.removeFromSuperview()
        liveTextOverlay = nil

        guard ImageAnalyzer.isSupported, cgImage.width >= 24, cgImage.height >= 24 else { return }

        liveTextTask = Task { @MainActor [weak self] in
            let analyzer = ImageAnalyzer()
            let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            guard let analysis = try? await analyzer.analyze(cgImage, orientation: .up, configuration: config),
                  !Task.isCancelled,
                  let self else {
                return
            }
            guard analysis.hasResults(for: [.text, .machineReadableCode]) else { return }
            let overlay = ImageAnalysisOverlayView(frame: self.bounds)
            overlay.autoresizingMask = [.width, .height]
            overlay.trackingImageView = self.trackingImageView
            overlay.preferredInteractionTypes = [.textSelection, .dataDetectors]
            overlay.isSupplementaryInterfaceHidden = true
            overlay.delegate = self
            overlay.analysis = analysis
            overlay.isHidden = self.liveTextSuspended
            self.addSubview(overlay, positioned: .below, relativeTo: self.chromeView)
            self.liveTextOverlay = overlay
            overlay.setContentsRectNeedsUpdate()
        }
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        let anyMod = cmdOrCtrl || flags.contains(.option) || flags.contains(.shift)
        switch Int(event.keyCode) {
        case kVK_Escape:
            return false
        case kVK_Space where !anyMod,
             kVK_ANSI_T where !anyMod:
            return false
        case kVK_ANSI_T where flags == .option:
            return false
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            return cmdOrCtrl || flags.contains(.option)
        default:
            return true
        }
    }

    @available(macOS 14.0, *)
    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        updatedMenuFor menu: NSMenu,
        for event: NSEvent,
        at point: CGPoint
    ) -> NSMenu {
        self.menu(for: event) ?? menu
    }

    func showBadgeTemporarily(_ text: String) {
        chromeView.badgeText = text
        chromeView.needsDisplay = true
        badgeClearTask?.cancel()
        badgeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            self?.chromeView.badgeText = nil
            self?.chromeView.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Image pixels are presented directly via GPU-backed `layer.contents` (zero CPU resampling on zoom/border toggle).
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        didStartFileDrag = false
        didDragWindow = false
        pendingCommandDragEvent = nil
        hadLiveSelectionOnMouseDown = hasActiveLiveTextSelection

        if event.clickCount == 2,
           !hadLiveSelectionOnMouseDown,
           !event.modifierFlags.contains(.option),
           !event.modifierFlags.contains(.command) {
            owner?.closeSelf()
            return
        }
        if event.modifierFlags.contains(.command) {
            pendingCommandDragEvent = event
            dragStartMouseScreen = NSEvent.mouseLocation
            dragStartWindowOrigin = nil
            return
        }
        dragStartMouseScreen = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        if let startEvent = pendingCommandDragEvent, let startMouse = dragStartMouseScreen, !didStartFileDrag {
            let cur = NSEvent.mouseLocation
            if hypot(cur.x - startMouse.x, cur.y - startMouse.y) >= 4.0 {
                didStartFileDrag = true
                beginCommandFileDrag(with: startEvent)
            }
            return
        }
        guard let startMouse = dragStartMouseScreen,
              let startOrigin = dragStartWindowOrigin,
              let win = window else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - startMouse.x
        let dy = cur.y - startMouse.y
        if hypot(dx, dy) >= 1.5 {
            didDragWindow = true
        }
        win.setFrameOrigin(NSPoint(
            x: startOrigin.x + dx,
            y: startOrigin.y + dy
        ))
    }

    override func mouseUp(with event: NSEvent) {
        if !didDragWindow && !didStartFileDrag && event.clickCount == 1 && hadLiveSelectionOnMouseDown {
            _ = clearLiveTextSelectionIfActive()
        }
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil
        pendingCommandDragEvent = nil
        didStartFileDrag = false
        didDragWindow = false
        hadLiveSelectionOnMouseDown = false
    }

    private func beginCommandFileDrag(with event: NSEvent) {
        guard let owner else { return }
        let cfg = owner.currentConfig()
        let baseName = cfg.nameStyle.formatBaseName()
        let promiseDelegate = PinFilePromiseDelegate(
            cgImage: owner.cgImage,
            backingScale: owner.backingScale,
            fileName: "\(baseName).png",
            smartCompress: cfg.smartPngCompression,
            quality: cfg.pngCompressionQuality
        )
        self.filePromiseDelegate = promiseDelegate

        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: promiseDelegate)
        let draggingItem = NSDraggingItem(pasteboardWriter: provider)
        let previewSide: CGFloat = 140
        let aspect = max(0.2, bounds.width / max(1, bounds.height))
        let previewSize = aspect >= 1
            ? NSSize(width: previewSide, height: max(28, previewSide / aspect))
            : NSSize(width: max(28, previewSide * aspect), height: previewSide)
        let localPt = convert(event.locationInWindow, from: nil)
        let previewRect = NSRect(
            x: localPt.x - previewSize.width * 0.5,
            y: localPt.y - previewSize.height * 0.5,
            width: previewSize.width,
            height: previewSize.height
        )
        let previewImage = NSImage(cgImage: owner.cgImage, size: previewSize)
        draggingItem.setDraggingFrame(previewRect, contents: previewImage)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil
        pendingCommandDragEvent = nil
        didStartFileDrag = false
        didDragWindow = false
        hadLiveSelectionOnMouseDown = false
    }

    override func scrollWheel(with event: NSEvent) {
        guard let owner else { return }
        // Ignore trackpad inertial momentum events so gentle gestures do not rocket to 400% or 20%.
        guard event.momentumPhase == [] else { return }
        let isPrecise = event.hasPreciseScrollingDeltas
        let delta = isPrecise ? event.scrollingDeltaY : event.deltaY
        guard abs(delta) > 0.05 else { return }
        let flags = event.modifierFlags
        if flags.contains(.control) || flags.contains(.command) {
            owner.adjustOpacity(delta: delta, isPrecise: isPrecise)
        } else {
            let loc = convert(event.locationInWindow, from: nil)
            owner.adjustZoom(delta: delta, anchorInWindow: loc, isPrecise: isPrecise)
        }
    }

    override func keyDown(with event: NSEvent) {
        if owner?.handlePanelKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    private func pinMenuIcon(_ symbolName: String, fallback: String? = nil) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            ?? fallback.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let img = base?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner else { return nil }
        let lang = owner.currentConfig().language
        let menu = NSMenu(title: L10n.tr("贴图", "Pin", in: lang))
        if activeLiveTextSelection != nil {
            let copySelItem = NSMenuItem(
                title: L10n.tr("复制选中文字", "Copy Selected Text", in: lang),
                action: #selector(onCopySelectedText),
                keyEquivalent: "c"
            )
            copySelItem.image = pinMenuIcon("text.badge.checkmark")
            copySelItem.target = self
            menu.addItem(copySelItem)
            menu.addItem(.separator())
        }

        let editItem = NSMenuItem(title: L10n.tr("标注", "Annotate", in: lang), action: #selector(onEdit), keyEquivalent: " ")
        editItem.keyEquivalentModifierMask = []
        editItem.image = pinMenuIcon("paintbrush.pointed")
        editItem.target = self
        menu.addItem(editItem)

        let ocrItem = NSMenuItem(title: L10n.tr("识字", "Extract Text (OCR)", in: lang), action: #selector(onOCR), keyEquivalent: "t")
        ocrItem.keyEquivalentModifierMask = []
        ocrItem.image = pinMenuIcon("text.viewfinder")
        ocrItem.target = self
        menu.addItem(ocrItem)

        let translateItem = NSMenuItem(title: L10n.tr("翻译文字", "Translate Text", in: lang), action: #selector(onTranslate), keyEquivalent: "")
        translateItem.image = pinMenuIcon("translate", fallback: "character.book.closed")
        translateItem.target = self
        menu.addItem(translateItem)

        let copyItem = NSMenuItem(title: L10n.tr("复制图片", "Copy Image"), action: #selector(onCopy), keyEquivalent: activeLiveTextSelection == nil ? "c" : "")
        copyItem.image = pinMenuIcon("doc.on.doc")
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: L10n.tr("保存", "Save"), action: #selector(onSave), keyEquivalent: "s")
        saveItem.image = pinMenuIcon("square.and.arrow.down")
        saveItem.target = self
        menu.addItem(saveItem)

        let saveAsItem = NSMenuItem(title: L10n.tr("另存为…", "Save As…"), action: #selector(onSaveAs), keyEquivalent: "s")
        saveAsItem.keyEquivalentModifierMask = [.command, .shift]
        saveAsItem.image = pinMenuIcon("folder")
        saveAsItem.target = self
        menu.addItem(saveAsItem)

        menu.addItem(.separator())

        let borderItem = NSMenuItem(
            title: owner.showBorder ? L10n.tr("隐藏边框", "Hide Border") : L10n.tr("显示边框", "Show Border"),
            action: #selector(onToggleBorder),
            keyEquivalent: ""
        )
        borderItem.image = pinMenuIcon("rectangle.inset.filled")
        borderItem.target = self
        menu.addItem(borderItem)

        let throughItem = NSMenuItem(title: L10n.tr("鼠标穿透", "Click-Through"), action: #selector(onClickThrough), keyEquivalent: "")
        throughItem.image = pinMenuIcon("cursorarrow.rays")
        throughItem.target = self
        menu.addItem(throughItem)

        let resetItem = NSMenuItem(title: L10n.tr("重置大小与透明度", "Reset Size & Opacity"), action: #selector(onReset), keyEquivalent: "")
        resetItem.image = pinMenuIcon("arrow.counterclockwise")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: L10n.tr("关闭", "Close"), action: #selector(onClose), keyEquivalent: "\u{1b}")
        closeItem.keyEquivalentModifierMask = []
        closeItem.image = pinMenuIcon("xmark")
        closeItem.target = self
        menu.addItem(closeItem)

        let closeAllItem = NSMenuItem(title: L10n.tr("关闭全部", "Close All"), action: #selector(onCloseAll), keyEquivalent: "")
        closeAllItem.image = pinMenuIcon("xmark.circle")
        closeAllItem.target = self
        menu.addItem(closeAllItem)
        return menu
    }

    @objc private func onCopySelectedText() { _ = owner?.copyLiveTextSelectionIfActive() }
    @objc private func onEdit() { owner?.requestInlineAnnotate() }
    @objc private func onOCR() { owner?.requestOCR() }
    @objc private func onTranslate() { owner?.requestTranslate() }
    @objc private func onCopy() { owner?.copyToClipboard() }
    @objc private func onSave() { owner?.savePin(forceDialog: false) }
    @objc private func onSaveAs() { owner?.savePin(forceDialog: true) }
    @objc private func onToggleBorder() {
        guard let owner else { return }
        owner.setShowBorder(!owner.showBorder)
    }
    @objc private func onClickThrough() { owner?.setClickThrough(true) }
    @objc private func onReset() { owner?.resetTransform() }
    @objc private func onClose() { owner?.closeSelf() }
    @objc private func onCloseAll() { owner?.closeAllPins() }
}
