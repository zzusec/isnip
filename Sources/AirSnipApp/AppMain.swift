import AppKit
import Carbon
import SwiftUI
import AirSnipCore

@MainActor
public final class AirSnipAppController: NSObject, ObservableObject, NSMenuDelegate {
    @Published public private(set) var config: AirSnipConfig
    @Published public private(set) var hotkeyRegistrationErrors: [String] = []

    public let hotkeyManager = GlobalHotkeyManager()
    public let pinManager = PinManager()
    public let ocrBubbleManager = OCRBubbleManager()
    public let otaUpdater = OTAUpdateManager()
    public var settingsController: SettingsWindowController?
    private var settingsCloseObserver: NSObjectProtocol?

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu(title: "iSnip")
    private var activeCaptureSession: CaptureSessionCoordinator?
    private var activeLongshotSession: LongshotSessionController?
    private var activeRecordingSession: ScreenRecordingSessionController?
    private var isCapturingSnapshots = false
    private let selectionTranslation = SelectionTranslationController()
    private var selectionSourceApplication: NSRunningApplication?
    public let configURL: URL

    private static let singleInstanceActivateNotification = Notification.Name("io.zzusec.airsnip.activateSettings")

    public init(configURL: URL = AirSnipConfig.defaultConfigFileURL()) {
        self.configURL = configURL
        let loadedConfig = AirSnipConfig.load(from: configURL)
        L10n.current = loadedConfig.language
        self.config = loadedConfig
        super.init()

        self.ocrBubbleManager.appLanguage = loadedConfig.language
        ToastHUD.preferredAppearance = Self.nsAppearance(for: loadedConfig.theme)
        // SettingsWindowController is created lazily in openSettings() and released on close
        // to keep idle resident memory minimal.

        pinManager.getConfig = { [weak self] in
            self?.config ?? AirSnipConfig()
        }
        pinManager.updateConfig = { [weak self] block in
            self?.updateConfig(block)
        }
        pinManager.onRequestAnnotatePin = { [weak self] pin in
            self?.startPinInlineEditSession(pin: pin)
        }
        pinManager.onRequestOCRPin = { [weak self] pin in
            guard let self else { return }
            let f = pin.window.frame
            let anchor = NSPoint(x: f.midX, y: f.midY)
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: pin.cgImage,
                anchorScreenPoint: anchor,
                config: self.config
            )
        }
        pinManager.onRequestTranslatePin = { [weak self] pin in
            guard let self, self.translationAvailable() else { return }
            let f = pin.window.frame
            let anchor = NSPoint(x: f.midX, y: f.midY)
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: pin.cgImage,
                anchorScreenPoint: anchor,
                config: self.config,
                translateOnCompletion: true
            )
        }

        ocrBubbleManager.onConfigChanged = { [weak self] lang, autoCopy, mergeBreaks in
            self?.updateConfig {
                $0.ocr.language = lang
                $0.ocr.autoCopy = autoCopy
                $0.ocr.mergeLineBreaks = mergeBreaks
            }
        }
        ocrBubbleManager.onTranslationTargetChanged = { [weak self] language in
            self?.updateConfig { $0.translation.targetLanguage = language }
        }
        selectionTranslation.canShowButton = { [weak self] in
            guard let self else { return false }
            return self.activeCaptureSession == nil
                && self.activeLongshotSession == nil
                && self.activeRecordingSession == nil
                && !self.isCapturingSnapshots
        }
        selectionTranslation.onTranslate = { [weak self] text, anchor in
            guard let self else { return }
            self.ocrBubbleManager.presentSelectedText(text, anchorScreenPoint: anchor, config: self.config)
        }

        hotkeyManager.onTrigger = { [weak self] action in
            guard let self else { return }
            switch action {
            case .screenshot:
                self.triggerCapture()
            case .windowCapture:
                self.triggerDirectWindowCapture()
            case .longshotCapture:
                self.triggerDirectLongshotCapture()
            case .recordCapture:
                self.triggerScreenRecordingHotkey(initialTargetMode: .area)
            case .windowRecordCapture:
                self.triggerScreenRecordingHotkey(initialTargetMode: .window)
            case .ocrCapture:
                self.triggerDirectOCRCapture()
            case .translateSelection:
                self.triggerSelectionTranslation()
            case .translateCapture:
                self.triggerOCRTranslation()
            case .pin:
                self.cleanupStaleCaptureSessionIfNeeded()
                if let active = self.activeCaptureSession, active.triggerPinActiveSelectionIfAvailable() {
                    return
                }
                self.triggerGlobalPinFromClipboard()
            case .pinBorderToggle:
                self.pinManager.toggleAllBorders()
            }
        }
        hotkeyManager.onRegistrationErrorsChanged = { [weak self] errs in
            self?.hotkeyRegistrationErrors = errs
        }
    }

    public static func installStandardEditMainMenuIfNeeded() {
        let app = NSApplication.shared
        guard app.mainMenu == nil else { return }

        let mainMenu = NSMenu(title: "MainMenu")

        let appMenuItem = NSMenuItem(title: "iSnip", action: nil, keyEquivalent: "")
        let appSubmenu = NSMenu(title: "iSnip")
        appSubmenu.addItem(
            withTitle: "Quit iSnip",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appSubmenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")

        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        undoItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)

        editMenu.addItem(.separator())

        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(cutItem)

        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(pasteItem)

        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(selectAllItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        app.mainMenu = mainMenu
    }

    private static func nsAppearance(for theme: ThemeSetting) -> NSAppearance? {
        switch theme {
        case .follow:
            return nil
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        }
    }

    private func syncThemeAppearance() {
        ToastHUD.preferredAppearance = Self.nsAppearance(for: config.theme)
        settingsController?.refreshTheme()
        otaUpdater.refreshTheme(config.theme)
        selectionTranslation.refreshTheme(config.theme)
    }

    public nonisolated static func cleanupOrphanedRecordingTempFiles(olderThan ageSeconds: TimeInterval = 12 * 60 * 60) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("isnip-recordings", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-ageSeconds)
        for item in items {
            let attrs = try? fm.attributesOfItem(atPath: item.path)
            let mtime = (attrs?[.modificationDate] as? Date)
                ?? (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime, mtime < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }

    public func bootstrap() {
        Self.installStandardEditMainMenuIfNeeded()
        syncThemeAppearance()
        setupStatusBarItem()
        hotkeyRegistrationErrors = hotkeyManager.apply(hotkeys: config.hotkeys)
        if #available(macOS 15.0, *) {
            selectionTranslation.setEnabled(config.translation.showSelectionButton)
        }
        OCRWorkerClient.shared.scheduleBackgroundPrewarm(languagePreference: config.ocr.language)
        Task.detached(priority: .utility) {
            Self.cleanupOrphanedRecordingTempFiles()
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onExternalShowSettings(_:)),
            name: Self.singleInstanceActivateNotification,
            object: nil
        )

        otaUpdater.startAutomaticChecks(appController: self)
    }

    @objc private func onExternalShowSettings(_ note: Notification) {
        openSettings()
    }

    public static func notifyExistingInstanceAndExitIfDuplicate() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        guard !others.isEmpty else { return }
        // A second background launch at login must not activate the running copy.
        if CommandLine.arguments.contains("--open-settings") {
            DistributedNotificationCenter.default().postNotificationName(
                singleInstanceActivateNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        exit(0)
    }

    public func updateConfig(_ mutate: (inout AirSnipConfig) -> Void) {
        let oldHotkeys = config.hotkeys
        let oldLang = config.language
        let oldTheme = config.theme
        let oldSelectionButton = config.translation.showSelectionButton
        let oldAutoCheckUpdate = config.autoCheckUpdate
        mutate(&config)
        L10n.current = config.language
        try? config.save(to: configURL)
        if config.theme != oldTheme {
            syncThemeAppearance()
        }
        if config.language != oldLang {
            ocrBubbleManager.appLanguage = config.language
            otaUpdater.appLanguage = config.language
            activeRecordingSession?.appLanguage = config.language
            selectionTranslation.refreshLanguage()
        }
        if config.autoCheckUpdate != oldAutoCheckUpdate {
            otaUpdater.syncAutoCheckSchedule()
        }
        if config.hotkeys != oldHotkeys || config.language != oldLang {
            hotkeyRegistrationErrors = hotkeyManager.apply(hotkeys: config.hotkeys, lang: config.language)
        }
        if config.translation.showSelectionButton != oldSelectionButton, #available(macOS 15.0, *) {
            if config.translation.showSelectionButton { SelectedTextService.requestAccess() }
            selectionTranslation.setEnabled(config.translation.showSelectionButton)
        }
    }

    // MARK: - Menu Bar Status Item

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = makeMenuBarTemplateIcon()
            button.toolTip = "iSnip"
        }
        statusMenu.delegate = self
        populateStatusMenu(statusMenu)
        item.menu = statusMenu
        self.statusItem = item
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populateStatusMenu(menu)
    }

    public func menuWillOpen(_ menu: NSMenu) {
        selectionSourceApplication = NSWorkspace.shared.frontmostApplication
    }

    private func menuIcon(_ symbolName: String, fallback: String? = nil) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .medium)
        let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            ?? fallback.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let img = base?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    private func applyMenuShortcut(_ binding: HotkeyBinding, to item: NSMenuItem, baseTitle: String) {
        if binding.isUnbound {
            item.title = baseTitle
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        if let mb = binding.mouseButton {
            item.title = "\(baseTitle)  (\(mb.displayName))"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        guard let kc = binding.keyCode, let keyEq = Self.menuKeyEquivalent(for: kc) else {
            item.title = "\(baseTitle)  (\(binding.displayString))"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        var mask: NSEvent.ModifierFlags = []
        if binding.modifiers.contains(.command) { mask.insert(.command) }
        if binding.modifiers.contains(.option)  { mask.insert(.option) }
        if binding.modifiers.contains(.control) { mask.insert(.control) }
        if binding.modifiers.contains(.shift)   { mask.insert(.shift) }
        item.title = baseTitle
        item.keyEquivalent = keyEq
        item.keyEquivalentModifierMask = mask
    }

    private static func menuKeyEquivalent(for keyCode: Int) -> String? {
        switch keyCode {
        case kVK_F1:  return String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2:  return String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3:  return String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4:  return String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5:  return String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6:  return String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7:  return String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8:  return String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9:  return String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: return String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: return String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: return String(UnicodeScalar(NSF12FunctionKey)!)
        case kVK_Space:  return " "
        case kVK_Return: return "\r"
        case kVK_Escape: return "\u{1b}"
        case kVK_Tab:    return "\t"
        default:
            let label = KeyCodeLabels.name(for: keyCode)
            if label.count == 1 {
                return label.lowercased()
            }
            return nil
        }
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        menu.autoenablesItems = false
        let l = config.language
        let isCaptureLocked = (activeRecordingSession != nil || activeLongshotSession != nil)

        if let rec = activeRecordingSession {
            switch rec.phase {
            case .recording, .paused:
                let stopTitle = L10n.tr("完成录制 (\(rec.formattedTimer))", "Stop Recording (\(rec.formattedTimer))", in: l)
                let stopItem = NSMenuItem(title: stopTitle, action: #selector(menuStopRecording), keyEquivalent: "")
                let stopShortcut = config.hotkeys.recordCapture.isUnbound
                    ? config.hotkeys.windowRecordCapture
                    : config.hotkeys.recordCapture
                applyMenuShortcut(stopShortcut, to: stopItem, baseTitle: stopTitle)
                stopItem.image = menuIcon("stop.circle.fill")
                stopItem.target = self
                menu.addItem(stopItem)

                let pauseTitle = (rec.phase == .paused)
                    ? L10n.tr("继续录制", "Resume Recording", in: l)
                    : L10n.tr("暂停录制", "Pause Recording", in: l)
                let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(menuTogglePauseRecording), keyEquivalent: "")
                pauseItem.image = menuIcon(rec.phase == .paused ? "play.circle" : "pause.circle")
                pauseItem.target = self
                menu.addItem(pauseItem)

                let cancelTitle = L10n.tr("取消录制", "Cancel Recording", in: l)
                let cancelItem = NSMenuItem(title: cancelTitle, action: #selector(menuCancelRecording), keyEquivalent: "")
                cancelItem.image = menuIcon("xmark.circle")
                cancelItem.target = self
                menu.addItem(cancelItem)
                menu.addItem(.separator())

            case .countdown, .starting:
                let cancelTitle = L10n.tr("取消录制", "Cancel Recording", in: l)
                let cancelItem = NSMenuItem(title: cancelTitle, action: #selector(menuCancelRecording), keyEquivalent: "")
                cancelItem.image = menuIcon("xmark.circle")
                cancelItem.target = self
                menu.addItem(cancelItem)
                menu.addItem(.separator())

            default:
                break
            }
        }

        if let rel = otaUpdater.availableRelease {
            let updateNowTitle = L10n.tr("更新至 v\(rel.version)…", "Update to v\(rel.version)…", in: l)
            let updateNowItem = NSMenuItem(title: updateNowTitle, action: #selector(menuPresentAvailableUpdate), keyEquivalent: "")
            updateNowItem.image = menuIcon("arrow.down.circle.fill")
            updateNowItem.target = self
            menu.addItem(updateNowItem)
            menu.addItem(.separator())
        }
        let capTitle = L10n.tr("截图", "Capture Area", in: l)
        let capItem = NSMenuItem(title: capTitle, action: #selector(menuCapture), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.screenshot, to: capItem, baseTitle: capTitle)
        capItem.image = menuIcon("viewfinder")
        capItem.target = self
        capItem.isEnabled = !isCaptureLocked
        menu.addItem(capItem)

        let winTitle = L10n.tr("窗体截图", "Capture Window", in: l)
        let winCapItem = NSMenuItem(title: winTitle, action: #selector(menuDirectWindowCapture), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.windowCapture, to: winCapItem, baseTitle: winTitle)
        winCapItem.image = menuIcon("macwindow")
        winCapItem.target = self
        winCapItem.isEnabled = !isCaptureLocked
        menu.addItem(winCapItem)

        let lsTitle = L10n.tr("页面长截图", "Scrolling Capture", in: l)
        let lsCapItem = NSMenuItem(title: lsTitle, action: #selector(menuDirectLongshotCapture), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.longshotCapture, to: lsCapItem, baseTitle: lsTitle)
        lsCapItem.image = menuIcon("arrow.up.and.down.text.horizontal")
        lsCapItem.target = self
        lsCapItem.isEnabled = !isCaptureLocked
        menu.addItem(lsCapItem)

        let recTitle = L10n.tr("屏幕录像", "Record Screen", in: l)
        let recItem = NSMenuItem(title: recTitle, action: #selector(menuScreenRecording), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.recordCapture, to: recItem, baseTitle: recTitle)
        recItem.image = menuIcon("record.circle")
        recItem.target = self
        recItem.isEnabled = !isCaptureLocked
        menu.addItem(recItem)

        let winRecTitle = L10n.tr("窗体录像", "Record Window", in: l)
        let winRecItem = NSMenuItem(title: winRecTitle, action: #selector(menuWindowRecording), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.windowRecordCapture, to: winRecItem, baseTitle: winRecTitle)
        winRecItem.image = menuIcon("macwindow.badge.plus")
        winRecItem.target = self
        winRecItem.isEnabled = !isCaptureLocked
        menu.addItem(winRecItem)

        let ocrTitle = L10n.tr("截图识字", "Capture & OCR", in: l)
        let ocrCapItem = NSMenuItem(title: ocrTitle, action: #selector(menuDirectOCRCapture), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.ocrCapture, to: ocrCapItem, baseTitle: ocrTitle)
        ocrCapItem.image = menuIcon("text.viewfinder")
        ocrCapItem.target = self
        ocrCapItem.isEnabled = !isCaptureLocked
        menu.addItem(ocrCapItem)

        let selTitle = L10n.tr("划词翻译", "Translate Selection", in: l)
        let selectionItem = NSMenuItem(title: selTitle, action: #selector(menuTranslateSelection), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.translateSelection, to: selectionItem, baseTitle: selTitle)
        selectionItem.image = menuIcon("character.bubble")
        selectionItem.target = self
        menu.addItem(selectionItem)

        let trCapTitle = L10n.tr("截图翻译", "Capture & Translate", in: l)
        let translateCaptureItem = NSMenuItem(title: trCapTitle, action: #selector(menuTranslateCapture), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.translateCapture, to: translateCaptureItem, baseTitle: trCapTitle)
        translateCaptureItem.image = menuIcon("translate", fallback: "character.book.closed")
        translateCaptureItem.target = self
        translateCaptureItem.isEnabled = !isCaptureLocked
        menu.addItem(translateCaptureItem)

        let pinTitle = L10n.tr("剪贴板贴图", "Pin from Clipboard", in: l)
        let pinItem = NSMenuItem(title: pinTitle, action: #selector(menuPinClipboard), keyEquivalent: "")
        applyMenuShortcut(config.hotkeys.pin, to: pinItem, baseTitle: pinTitle)
        pinItem.image = menuIcon("pin")
        pinItem.target = self
        menu.addItem(pinItem)

        menu.addItem(.separator())

        let ocrClipItem = NSMenuItem(title: L10n.tr("识别剪贴板文字", "OCR from Clipboard", in: l), action: #selector(menuOCRClipboard), keyEquivalent: "")
        ocrClipItem.image = menuIcon("doc.text.viewfinder")
        ocrClipItem.target = self
        menu.addItem(ocrClipItem)

        let ocrFileItem = NSMenuItem(title: L10n.tr("识别图片文字…", "OCR from Image File…", in: l), action: #selector(menuOCRFile), keyEquivalent: "")
        ocrFileItem.image = menuIcon("photo.badge.magnifyingglass")
        ocrFileItem.target = self
        menu.addItem(ocrFileItem)

        if pinManager.count > 0 {
            menu.addItem(.separator())
            if pinManager.hasClickThroughPins {
                let restoreItem = NSMenuItem(title: L10n.tr("取消贴图穿透", "Disable Click-Through", in: l), action: #selector(menuRestoreClickThrough), keyEquivalent: "")
                restoreItem.image = menuIcon("cursorarrow.click.2")
                restoreItem.target = self
                menu.addItem(restoreItem)
            }
            let closePins = NSMenuItem(title: L10n.tr("关闭全部贴图", "Close All Pins", in: l), action: #selector(menuCloseAllPins), keyEquivalent: "")
            closePins.image = menuIcon("xmark.circle")
            closePins.target = self
            menu.addItem(closePins)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: L10n.tr("设置…", "Settings…", in: l), action: #selector(menuSettings), keyEquivalent: ",")
        settingsItem.image = menuIcon("gearshape")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let checkUpdateItem = NSMenuItem(title: L10n.tr("检查更新…", "Check for Updates…", in: l), action: #selector(menuCheckForUpdates), keyEquivalent: "")
        checkUpdateItem.image = menuIcon("arrow.triangle.2.circlepath")
        checkUpdateItem.target = self
        menu.addItem(checkUpdateItem)

        let quitItem = NSMenuItem(title: L10n.tr("退出", "Quit iSnip", in: l), action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.image = menuIcon("power")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuCapture() {
        startScreenCaptureOverlay(mode: .normalCapture, fromMenu: true)
    }
    @objc private func menuDirectWindowCapture() {
        startScreenCaptureOverlay(mode: .directWindowCapture, fromMenu: true)
    }
    @objc private func menuDirectLongshotCapture() {
        startScreenCaptureOverlay(mode: .directLongshotCapture, fromMenu: true)
    }
    @objc private func menuScreenRecording() {
        triggerScreenRecording(fromMenu: true, initialTargetMode: .area)
    }
    @objc private func menuWindowRecording() {
        triggerScreenRecording(fromMenu: true, initialTargetMode: .window)
    }
    @objc private func menuStopRecording() {
        activeRecordingSession?.finishAndSave(forceDialog: NSEvent.modifierFlags.contains(.option))
    }
    @objc private func menuTogglePauseRecording() {
        activeRecordingSession?.togglePause()
    }
    @objc private func menuCancelRecording() {
        activeRecordingSession?.cancel()
    }
    @objc private func menuDirectOCRCapture() {
        startScreenCaptureOverlay(mode: .directOCRCapture, fromMenu: true)
    }
    @objc private func menuTranslateSelection() {
        triggerSelectionTranslation(from: selectionSourceApplication)
    }
    @objc private func menuTranslateCapture() {
        triggerOCRTranslation(fromMenu: true)
    }
    @objc private func menuPinClipboard() { triggerGlobalPinFromClipboard() }
    @objc private func menuOCRClipboard() { triggerOCRFromClipboard() }
    @objc private func menuOCRFile() { triggerOCRFromFile() }
    @objc private func menuRestoreClickThrough() { pinManager.restoreAllClickThrough() }
    @objc private func menuCloseAllPins() { pinManager.closeAll() }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuPresentAvailableUpdate() { otaUpdater.presentAvailableUpdate() }
    @objc private func menuCheckForUpdates() { otaUpdater.checkManually() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    private func makeMenuBarTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineWidth(1.55)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // Four precision optical viewfinder corner brackets (matching the iSnip 3D AppIcon)
            let minX: CGFloat = 2.5
            let maxX: CGFloat = 15.5
            let minY: CGFloat = 3.0
            let maxY: CGFloat = 15.0
            let arm: CGFloat = 3.6
            let r: CGFloat = 2.0

            // Top-left
            ctx.move(to: CGPoint(x: minX, y: maxY - arm))
            ctx.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX + arm, y: maxY), radius: r)
            ctx.addLine(to: CGPoint(x: minX + arm, y: maxY))
            // Top-right
            ctx.move(to: CGPoint(x: maxX - arm, y: maxY))
            ctx.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX, y: maxY - arm), radius: r)
            ctx.addLine(to: CGPoint(x: maxX, y: maxY - arm))
            // Bottom-left
            ctx.move(to: CGPoint(x: minX, y: minY + arm))
            ctx.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX + arm, y: minY), radius: r)
            ctx.addLine(to: CGPoint(x: minX + arm, y: minY))
            // Bottom-right
            ctx.move(to: CGPoint(x: maxX - arm, y: minY))
            ctx.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX, y: minY + arm), radius: r)
            ctx.addLine(to: CGPoint(x: maxX, y: minY + arm))
            ctx.strokePath()

            // Center optical aperture ring + subtle focus dot
            ctx.setLineWidth(1.35)
            ctx.strokeEllipse(in: CGRect(x: 6.3, y: 6.3, width: 5.4, height: 5.4))
            ctx.fillEllipse(in: CGRect(x: 8.2, y: 8.2, width: 1.6, height: 1.6))
            return true
        }
        img.isTemplate = true
        return img
    }

    private func makeRecordingStatusBarDotIcon(paused: Bool) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let fill = paused
                ? CGColor(srgbRed: 0.94, green: 0.62, blue: 0.18, alpha: 1.0)
                : CGColor(srgbRed: 0.93, green: 0.23, blue: 0.23, alpha: 1.0)
            ctx.setFillColor(fill)
            ctx.fillEllipse(in: CGRect(x: 2.0, y: 2.0, width: 8.0, height: 8.0))
            return true
        }
        img.isTemplate = false
        return img
    }

    private func syncStatusBarRecordingIndicator(phase: ScreenRecordingSessionController.Phase, elapsed: TimeInterval) {
        guard let item = statusItem, let button = item.button else { return }
        switch phase {
        case .recording, .paused:
            item.length = NSStatusItem.variableLength
            button.image = makeRecordingStatusBarDotIcon(paused: phase == .paused)
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.title = " \(RecordingVideoSpec.formatDuration(elapsed))"
        default:
            item.length = NSStatusItem.squareLength
            button.title = ""
            button.image = makeMenuBarTemplateIcon()
            button.imagePosition = .imageOnly
        }
    }

    public func openSettings() {
        if settingsController == nil {
            settingsController = SettingsWindowController(appController: self)
            installSettingsCloseObserverIfNeeded()
        }
        settingsController?.show()
    }

    private func installSettingsCloseObserverIfNeeded() {
        guard settingsCloseObserver == nil else { return }
        settingsCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let closedWindow = note.object as? NSWindow,
                  closedWindow.toolbar?.identifier == "io.zzusec.airsnip.settings.toolbar" else {
                return
            }
            MainActor.assumeIsolated {
                self?.hotkeyManager.setSuspended(false)
            }
            DispatchQueue.main.async { [weak self, weak closedWindow] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let closedWindow, closedWindow.isVisible { return }
                    self.settingsController = nil
                    if let observer = self.settingsCloseObserver {
                        NotificationCenter.default.removeObserver(observer)
                        self.settingsCloseObserver = nil
                    }
                    MemoryReclaimer.schedule()
                }
            }
        }
    }

    public func triggerCapture() {
        startScreenCaptureOverlay(mode: .normalCapture)
    }

    public func triggerDirectWindowCapture() {
        startScreenCaptureOverlay(mode: .directWindowCapture)
    }

    public func triggerDirectLongshotCapture() {
        startScreenCaptureOverlay(mode: .directLongshotCapture)
    }

    public func triggerScreenRecordingHotkey(initialTargetMode: ScreenRecordingSessionController.TargetMode = .area) {
        if let rec = activeRecordingSession {
            switch rec.phase {
            case .recording, .paused:
                rec.finishAndSave(forceDialog: false)
            case .selecting:
                if initialTargetMode == .window && rec.targetMode != .window {
                    rec.setTargetMode(.window)
                } else {
                    rec.cancel()
                }
            case .countdown:
                rec.cancel()
            default:
                break
            }
            return
        }
        triggerScreenRecording(fromMenu: false, initialTargetMode: initialTargetMode)
    }

    public func triggerScreenRecording(
        fromMenu: Bool = false,
        initialTargetMode: ScreenRecordingSessionController.TargetMode = .area
    ) {
        guard activeRecordingSession == nil, activeLongshotSession == nil, !isCapturingSnapshots else { return }
        if let existing = activeCaptureSession {
            existing.cancelSession()
            activeCaptureSession = nil
        }
        let startBlock: @MainActor () -> Void = { [weak self] in
            guard let self, self.activeRecordingSession == nil else { return }
            let rec = self.makeRecordingSessionController()
            self.activeRecordingSession = rec
            rec.startInteractiveSelection(initialTargetMode: initialTargetMode)
        }
        if fromMenu {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 140_000_000)
                startBlock()
            }
        } else {
            startBlock()
        }
    }

    public func triggerDirectOCRCapture() {
        startScreenCaptureOverlay(mode: .directOCRCapture)
    }

    public func triggerSelectionTranslation(from application: NSRunningApplication? = nil) {
        guard translationAvailable(), activeCaptureSession == nil, activeLongshotSession == nil, !isCapturingSnapshots else { return }
        guard let app = application ?? NSWorkspace.shared.frontmostApplication else {
            ToastHUD.show(L10n.tr("未读取到选中文字，可使用截图翻译", "No selected text found — try Capture & Translate", in: config.language), symbol: "text.viewfinder", tint: .systemOrange, duration: 3)
            return
        }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        let anchor = NSEvent.mouseLocation
        let lang = config.language
        Task { @MainActor [weak self] in
            let readResult: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                Result { try SelectedTextService.readSelection(processID: pid, bundleIdentifier: bundleID) }
            }.value
            guard let self else { return }
            switch readResult {
            case .success(let text):
                self.ocrBubbleManager.presentSelectedText(text, anchorScreenPoint: anchor, config: self.config)
            case .failure(SelectedTextService.SelectionError.permissionRequired):
                SelectedTextService.requestAccess()
                ToastHUD.show(L10n.tr("请开启 iSnip 的辅助功能权限", "Please grant Accessibility access to iSnip", in: lang), symbol: "hand.raised", tint: .systemOrange, duration: 3)
            case .failure:
                ToastHUD.show(L10n.tr("未读取到选中文字，可使用截图翻译", "No selected text found — try Capture & Translate", in: lang), symbol: "text.viewfinder", tint: .systemOrange, duration: 3)
            }
        }
    }

    public func triggerOCRTranslation(fromMenu: Bool = false) {
        guard translationAvailable() else { return }
        startScreenCaptureOverlay(mode: .directOCRCapture, fromMenu: fromMenu, translateOCR: true)
    }

    private func translationAvailable() -> Bool {
        if #available(macOS 15.0, *) { return true }
        ToastHUD.show(L10n.tr("系统翻译需要 macOS 15 或更新版本", "System Translation requires macOS 15 or later", in: config.language), symbol: "info.circle", tint: .systemOrange, duration: 3)
        return false
    }

    private func cleanupStaleCaptureSessionIfNeeded() {
        if let existing = activeCaptureSession, !existing.hasVisibleWindows {
            existing.cancelSession()
            activeCaptureSession = nil
        }
    }

    private func startScreenCaptureOverlay(mode: CaptureSessionCoordinator.SessionMode, fromMenu: Bool = false, translateOCR: Bool = false) {
        guard activeLongshotSession == nil, activeRecordingSession == nil, !isCapturingSnapshots else { return }

        if let existing = activeCaptureSession {
            if !existing.hasVisibleWindows || fromMenu {
                existing.cancelSession()
                activeCaptureSession = nil
            } else {
                existing.refocus()
                return
            }
        }

        isCapturingSnapshots = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCapturingSnapshots = false }
            if fromMenu {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            do {
                let snapshots = try await ScreenCaptureService.captureAllDisplays()
                guard !snapshots.isEmpty else { return }
                let coordinator = self.makeSessionCoordinator(mode: mode, translateOCR: translateOCR)
                self.activeCaptureSession = coordinator
                coordinator.startWithSnapshots(snapshots)
            } catch {
                ScreenCaptureService.showPermissionGuidanceAlert(error: error)
            }
        }
    }

    public func triggerOCRFromClipboard() {
        guard let clip = OutputService.readImageFromClipboard() else {
            ToastHUD.show(L10n.tr("剪贴板无图片", "No image in clipboard", in: config.language))
            return
        }
        ocrBubbleManager.recognizeAndPresent(
            rawSelectionImage: clip.cgImage,
            anchorScreenPoint: nil,
            config: config
        )
    }

    public func triggerOCRFromFile() {
        guard let cg = OutputService.readImageFromFileDialog() else {
            return
        }
        ocrBubbleManager.recognizeAndPresent(
            rawSelectionImage: cg,
            anchorScreenPoint: nil,
            config: config
        )
    }

    public func triggerGlobalPinFromClipboard() {
        cleanupStaleCaptureSessionIfNeeded()
        guard activeCaptureSession == nil else { return }
        guard let clip = OutputService.readImageFromClipboard() else {
            // Silent ignore when clipboard contains text or no image (matches AirSnip ADR)
            return
        }
        let scale = Double(clip.cgImage.width) / max(1.0, Double(clip.pointSize.width))
        var pinCfg = config
        pinCfg.pinPosition = .center
        pinManager.createPin(
            cgImage: clip.cgImage,
            backingScale: max(1.0, scale),
            preferredScreenOriginAppKit: nil,
            config: pinCfg
        )
    }

    private func startPinInlineEditSession(pin: PinWindowController) {
        cleanupStaleCaptureSessionIfNeeded()
        guard activeCaptureSession == nil, activeLongshotSession == nil, activeRecordingSession == nil, !isCapturingSnapshots, !pin.isClosed else { return }
        let coordinator = makeSessionCoordinator(mode: .inlinePinEdit(pin))
        activeCaptureSession = coordinator
        coordinator.startPinInlineEdit(pin: pin)
    }

    private func startStandaloneAnnotateSession(image: CGImage, scale: Double, screen: NSScreen) {
        cleanupStaleCaptureSessionIfNeeded()
        guard activeCaptureSession == nil else { return }
        let coordinator = makeSessionCoordinator(mode: .standaloneImageEdit(image, scale, screen))
        activeCaptureSession = coordinator
        coordinator.startStandaloneImageEdit(cgImage: image, backingScale: scale, screen: screen)
    }

    private func makeSessionCoordinator(mode: CaptureSessionCoordinator.SessionMode, translateOCR: Bool = false) -> CaptureSessionCoordinator {
        let coordinator = CaptureSessionCoordinator(config: config, mode: mode)
        coordinator.isTranslatingOCRCapture = translateOCR

        coordinator.onConfigMutated = { [weak self] updated in
            self?.config = updated
        }
        coordinator.onCompleteCopy = { [weak self] cgImg, scale in
            let currentCfg = self?.config
            let showToast = currentCfg?.showCompletionToast ?? true
            OutputService.copyImageToClipboard(cgImg, backingScale: scale, config: currentCfg) { _ in
                guard showToast else { return }
                ToastHUD.show(L10n.tr("已复制", "Copied"))
            }
        }
        coordinator.onCompleteSave = { [weak self] cgImg, scale, forceDialog, cfg in
            let showToast = cfg.showCompletionToast
            let cfgSaveURL = self?.configURL ?? AirSnipConfig.defaultConfigFileURL()
            guard OutputService.saveImage(
                for: cgImg,
                backingScale: scale,
                config: &cfg,
                forceDialog: forceDialog,
                configSaveURL: cfgSaveURL
            ) != nil else {
                return false
            }
            self?.updateConfig { current in
                current.lastSaveFormat = cfg.lastSaveFormat
                current.smartPngCompression = cfg.smartPngCompression
                current.pngCompressionQuality = cfg.pngCompressionQuality
                current.lastSaveDirectory = cfg.lastSaveDirectory
            }
            if showToast {
                ToastHUD.show(L10n.tr("已保存", "Saved"))
            }
            return true
        }
        coordinator.onCompletePin = { [weak self] cgImg, scale, origin in
            guard let self else { return }
            self.pinManager.createPin(
                cgImage: cgImg,
                backingScale: scale,
                preferredScreenOriginAppKit: origin,
                config: self.config
            )
        }
        coordinator.onStartOCR = { [weak self] rawImg, anchor in
            guard let self else { return }
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: rawImg,
                anchorScreenPoint: anchor,
                config: self.config,
                translateOnCompletion: translateOCR
            )
        }
        coordinator.onStartTranslateOCR = { [weak self] rawImg, anchor in
            guard let self, self.translationAvailable() else { return }
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: rawImg,
                anchorScreenPoint: anchor,
                config: self.config,
                translateOnCompletion: true
            )
        }
        coordinator.onStartLongshot = { [weak self] screen, vpRect, initBuf, forceAutoScroll in
            guard let self else { return }
            self.beginLongshotSession(
                screen: screen,
                viewportTopDown: vpRect,
                initialCrop: initBuf,
                forceAutoScroll: forceAutoScroll
            )
        }
        coordinator.onStartRecording = { [weak self] screen, vpRect, windowID in
            guard let self else { return }
            self.beginImmediateRecordingSession(screen: screen, regionTopDown: vpRect, windowID: windowID)
        }
        coordinator.onSessionEnded = { [weak self] in
            self?.activeCaptureSession = nil
            MemoryReclaimer.schedule()
        }
        return coordinator
    }

    private func beginLongshotSession(
        screen: NSScreen,
        viewportTopDown: ASRect,
        initialCrop: PixelBufferRGBA,
        forceAutoScroll: Bool
    ) {
        let ls = LongshotSessionController(
            screen: screen,
            viewportTopDown: viewportTopDown,
            initialCrop: initialCrop,
            config: config,
            autoStartScroll: forceAutoScroll || config.longshotAutoScroll
        )
        ls.onSpeedChanged = { [weak self] newSpeed in
            self?.updateConfig { $0.longshotScrollSpeed = newSpeed }
        }
        ls.onFinishCopy = { [weak self] cgImg, scale in
            let currentCfg = self?.config
            let showToast = currentCfg?.showCompletionToast ?? true
            self?.activeLongshotSession = nil
            MemoryReclaimer.schedule()
            OutputService.copyImageToClipboard(cgImg, backingScale: scale, config: currentCfg) { _ in
                guard showToast else { return }
                ToastHUD.show(L10n.tr("已复制", "Copied"))
            }
        }
        ls.onFinishSave = { [weak self] cgImg, scale, forceDialog in
            guard let self else { return }
            self.activeLongshotSession = nil
            MemoryReclaimer.schedule()
            var cfg = self.config
            let showToast = cfg.showCompletionToast
            let isSilentDirectSave = !forceDialog && !cfg.askBeforeSave
            if OutputService.saveImage(
                for: cgImg,
                backingScale: scale,
                config: &cfg,
                forceDialog: forceDialog,
                configSaveURL: self.configURL
            ) != nil {
                self.updateConfig { current in
                    current.lastSaveFormat = cfg.lastSaveFormat
                    current.smartPngCompression = cfg.smartPngCompression
                    current.pngCompressionQuality = cfg.pngCompressionQuality
                    current.lastSaveDirectory = cfg.lastSaveDirectory
                }
                if isSilentDirectSave {
                    OutputService.copyImageToClipboard(cgImg, backingScale: scale, config: self.config)
                }
                if showToast {
                    ToastHUD.show(L10n.tr("已保存", "Saved"))
                }
            }
        }
        ls.onFinishEdit = { [weak self] cgImg, scale, scr in
            self?.activeLongshotSession = nil
            MemoryReclaimer.schedule()
            self?.startStandaloneAnnotateSession(image: cgImg, scale: scale, screen: scr)
        }
        ls.onFinishOCR = { [weak self] cgImg in
            guard let self else { return }
            self.activeLongshotSession = nil
            MemoryReclaimer.schedule()
            self.ocrBubbleManager.recognizeAndPresent(
                rawSelectionImage: cgImg,
                anchorScreenPoint: nil,
                config: self.config
            )
        }
        ls.onCancel = { [weak self] in
            self?.activeLongshotSession = nil
            MemoryReclaimer.schedule()
        }
        activeLongshotSession = ls
        ls.start()
    }

    private func beginImmediateRecordingSession(screen: NSScreen, regionTopDown: ASRect, windowID: UInt32? = nil) {
        guard activeRecordingSession == nil else { return }
        let rec = makeRecordingSessionController()
        activeRecordingSession = rec
        rec.startImmediateRecording(screen: screen, regionTopDown: regionTopDown, windowID: windowID)
    }

    private func makeRecordingSessionController() -> ScreenRecordingSessionController {
        let rec = ScreenRecordingSessionController(config: config)
        rec.onRecordingConfigChanged = { [weak self] updatedRecCfg in
            self?.updateConfig { $0.recording = updatedRecCfg }
        }
        rec.onRecordingStateChanged = { [weak self] phase, elapsed in
            self?.syncStatusBarRecordingIndicator(phase: phase, elapsed: elapsed)
        }
        rec.onFinishRecording = { [weak self] outcome, forceDialog in
            guard let self else {
                try? FileManager.default.removeItem(at: outcome.temporaryFileURL)
                return
            }
            self.activeRecordingSession = nil
            self.syncStatusBarRecordingIndicator(phase: .stopped, elapsed: 0)
            var cfg = self.config
            let showToast = cfg.showCompletionToast
            if let savedURL = OutputService.saveRecording(
                outcome: outcome,
                config: &cfg,
                forceDialog: forceDialog,
                configSaveURL: self.configURL
            ) {
                self.updateConfig { current in
                    current.lastSaveDirectory = cfg.lastSaveDirectory
                }
                if showToast {
                    let durText = RecordingVideoSpec.formatDuration(outcome.durationSeconds)
                    let msg = cfg.recording.copyFileToClipboard
                        ? L10n.tr("录屏已保存并复制 (\(durText))", "Saved & Copied (\(durText))", in: cfg.language)
                        : L10n.tr("录屏已保存 (\(durText))", "Recording Saved (\(durText))", in: cfg.language)
                    ToastHUD.show(
                        msg,
                        symbol: "video.fill",
                        duration: 3.4,
                        actionTitle: L10n.tr("访达", "Finder", in: cfg.language),
                        onAction: {
                            NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                        }
                    )
                }
            }
            MemoryReclaimer.schedule()
        }
        rec.onGIFConversionFailedWithSource = { [weak self] preservedMP4URL, durationSec, width, height, errMsg in
            guard let self else {
                try? FileManager.default.removeItem(at: preservedMP4URL)
                return
            }
            self.activeRecordingSession = nil
            self.syncStatusBarRecordingIndicator(phase: .stopped, elapsed: 0)
            var cfg = self.config
            let showToast = cfg.showCompletionToast
            if let savedURL = OutputService.recoverPreservedMP4AfterGIFFailure(
                preservedMP4URL: preservedMP4URL,
                durationSeconds: durationSec,
                pixelWidth: width,
                pixelHeight: height,
                errorMessage: errMsg,
                config: &cfg,
                configSaveURL: self.configURL
            ) {
                self.updateConfig { current in
                    current.lastSaveDirectory = cfg.lastSaveDirectory
                }
                if showToast {
                    let durText = RecordingVideoSpec.formatDuration(durationSec)
                    ToastHUD.show(
                        L10n.tr("已恢复并保存 MP4 原片 (\(durText))", "Recovered & Saved Original MP4 (\(durText))", in: cfg.language),
                        symbol: "video.fill",
                        duration: 3.4,
                        actionTitle: L10n.tr("访达", "Finder", in: cfg.language),
                        onAction: {
                            NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                        }
                    )
                }
            }
            MemoryReclaimer.schedule()
        }
        rec.onCancel = { [weak self] in
            self?.activeRecordingSession = nil
            self?.syncStatusBarRecordingIndicator(phase: .stopped, elapsed: 0)
            MemoryReclaimer.schedule()
        }
        return rec
    }

    public var hasProtectedActiveRecording: Bool {
        guard let rec = activeRecordingSession else { return false }
        switch rec.phase {
        case .recording, .paused, .finalizing:
            return true
        default:
            return false
        }
    }

    public func confirmReadyForOTAInstall() -> Bool {
        guard hasProtectedActiveRecording else { return true }
        let lang = config.language
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr(
            "正在屏幕录像，是否放弃当前录制并立即安装更新？",
            "Screen recording is in progress. Discard current recording and install update now?",
            in: lang
        )
        alert.informativeText = L10n.tr(
            "建议先选择「暂不更新」，完成并保存当前录屏后再升级；选择「放弃录像并更新」将丢弃未保存的录制内容。",
            "Choose Keep Recording to finish and save your recording first, or Discard & Update to discard the unsaved recording.",
            in: lang
        )
        alert.addButton(withTitle: L10n.tr("暂不更新（继续录屏）", "Keep Recording", in: lang))
        alert.addButton(withTitle: L10n.tr("放弃录像并更新", "Discard & Update", in: lang))
        if alert.runModal() == .alertSecondButtonReturn {
            discardActiveRecordingSynchronouslyForTermination()
            return true
        }
        return false
    }

    public func notifyTerminationCancelled() {
        otaUpdater.handleTerminationCancelled()
    }

    public func discardActiveRecordingSynchronouslyForTermination() {
        activeRecordingSession?.cancel()
        activeRecordingSession = nil
        let fm = FileManager.default
        let recTempDir = fm.temporaryDirectory.appendingPathComponent("isnip-recordings", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: recTempDir, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
    }

    public func cancelActiveRecordingOnTerminate() {
        activeRecordingSession?.cancel()
        activeRecordingSession = nil
    }
}

public final class AirSnipAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AirSnipAppController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let ctrl = AirSnipAppController()
        self.controller = ctrl
        ctrl.bootstrap()

        if CommandLine.arguments.contains("--open-settings") {
            ctrl.openSettings()
        }
        if CommandLine.arguments.contains("--request-screen-capture") {
            _ = ScreenCaptureService.requestScreenCapturePermissionIfNeeded()
        }
    }

    nonisolated static func isLoginOrRestore(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || event?.paramDescriptor(forKeyword: keyAERestoreAppState)?.enumCodeValue == kAEYes
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !Self.isLoginOrRestore(NSAppleEventManager.shared().currentAppleEvent) else { return false }
        controller?.openSettings()
        return true
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let ctrl = controller, ctrl.hasProtectedActiveRecording else {
                return .terminateNow
            }
            let lang = ctrl.config.language
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.tr(
                "正在屏幕录像，是否放弃当前录制并退出？",
                "Screen recording is in progress. Discard current recording and quit?",
                in: lang
            )
            alert.informativeText = L10n.tr(
                "直接退出将丢弃尚未保存的录像内容。",
                "Quitting now will discard the unsaved screen recording.",
                in: lang
            )
            alert.addButton(withTitle: L10n.tr("退出", "Quit", in: lang))
            alert.addButton(withTitle: L10n.tr("取消", "Cancel", in: lang))
            if alert.runModal() == .alertFirstButtonReturn {
                ctrl.discardActiveRecordingSynchronouslyForTermination()
                return .terminateNow
            }
            ctrl.notifyTerminationCancelled()
            return .terminateCancel
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            controller?.cancelActiveRecordingOnTerminate()
        }
        OCRWorkerClient.shared.terminateWorkerIfRunning()
    }
}

@main
public enum AirSnipMain {
    public static func main() {
        if CommandLine.arguments.contains("--ocr-worker") {
            OCRWorkerProcess.runMainLoop()
        }
        if let faultIdx = CommandLine.arguments.firstIndex(of: "--write-fault-self-test"),
           faultIdx + 1 < CommandLine.arguments.count {
            let ok = SmokeTestRunner.runIsolatedWriteFaultProbe(targetFilePath: CommandLine.arguments[faultIdx + 1])
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--ota-self-test") {
            let ok = OTAUpdateManager.runSelfTest()
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--window-capture-self-test") {
            let ok = MainActor.assumeIsolated { SmokeTestRunner.runWindowCaptureChecks() }
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--translation-self-test") {
            let ok = MainActor.assumeIsolated { SmokeTestRunner.runTranslationChecks() }
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--recording-self-test") {
            let ok = MainActor.assumeIsolated { SmokeTestRunner.runScreenRecordingChecks() }
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--smoke-test") {
            let ok = SmokeTestRunner.run()
            exit(ok ? 0 : 1)
        }

        AirSnipAppController.notifyExistingInstanceAndExitIfDuplicate()

        let app = NSApplication.shared
        let delegate = AirSnipAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
