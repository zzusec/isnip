import AppKit
import Carbon
import SwiftUI
import AirSnipCore

private let dingDingServiceURL = URL(string: "https://dingding.yinso.com")!

@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private weak var appController: AirSnipAppController?
    nonisolated(unsafe) private var windowCloseObserver: NSObjectProtocol?

    public init(appController: AirSnipAppController) {
        self.appController = appController
    }

    deinit {
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func show() {
        guard let appController else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let win = window {
            applyTheme(appController.config.theme, to: win)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "iSnip"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.minSize = NSSize(width: 860, height: 520)

        let toolbar = NSToolbar(identifier: "io.zzusec.airsnip.settings.toolbar")
        toolbar.showsBaselineSeparator = false
        win.toolbar = toolbar
        win.toolbarStyle = .unified

        win.center()
        win.isReleasedWhenClosed = false
        applyTheme(appController.config.theme, to: win)
        win.contentView = NSHostingView(rootView: SettingsRootView(app: appController))
        self.window = win
        if let oldObs = windowCloseObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appController?.hotkeyManager.setSuspended(false)
            }
        }
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    public func hide() {
        appController?.hotkeyManager.setSuspended(false)
        window?.orderOut(nil)
    }

    public func refreshTheme() {
        if let win = window, let appController {
            applyTheme(appController.config.theme, to: win)
        }
    }

    private func applyTheme(_ theme: ThemeSetting, to win: NSWindow) {
        switch theme {
        case .follow:
            win.appearance = nil
            win.backgroundColor = .windowBackgroundColor
        case .light:
            win.appearance = NSAppearance(named: .aqua)
            win.backgroundColor = NSColor(srgbRed: 0.969, green: 0.969, blue: 0.973, alpha: 1.0)
        case .dark:
            win.appearance = NSAppearance(named: .darkAqua)
            win.backgroundColor = NSColor(srgbRed: 0.075, green: 0.075, blue: 0.086, alpha: 1.0)
        }
    }
}

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case captureAndPin
    case toolbar
    case hotkeys
    case editor
    case ocr
    case about

    public var id: String { rawValue }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .general: return lang.isEnglish ? "General" : "通用"
        case .captureAndPin: return lang.isEnglish ? "Capture" : "截图与录屏"
        case .toolbar: return lang.isEnglish ? "Toolbar" : "工具栏"
        case .hotkeys: return lang.isEnglish ? "Shortcuts" : "快捷键"
        case .editor: return lang.isEnglish ? "Annotation" : "标注"
        case .ocr: return lang.isEnglish ? "OCR & Translate" : "OCR 与翻译"
        case .about: return lang.isEnglish ? "About" : "关于"
        }
    }
}

public struct SettingsRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var app: AirSnipAppController
    @ObservedObject var otaUpdater: OTAUpdateManager
    @State private var selectedTab: SettingsTab
    @State private var searchQuery: String
    @State private var recordingSlot: String?
    @State private var showDingDingQR: Bool

    public init(
        app: AirSnipAppController,
        initialTab: SettingsTab = .general,
        initialSearchQuery: String = "",
        initialShowDingDingQR: Bool = false
    ) {
        self.app = app
        self.otaUpdater = app.otaUpdater
        self._selectedTab = State(initialValue: initialTab)
        self._searchQuery = State(initialValue: initialSearchQuery)
        self._showDingDingQR = State(initialValue: initialShowDingDingQR)
    }

    private var lang: AppLanguage { app.config.language }

    private var trimmedSearch: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func presentDingDingQR() {
        withAnimation(.easeOut(duration: 0.15)) {
            showDingDingQR = true
        }
    }

    public var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        ZStack {
            VStack(spacing: 0) {
                // Row 1: Clean Unified Brand Header Bar (Traffic Lights + Brand + Refresh & Settings)
                HStack(spacing: 0) {
                    HStack(spacing: 7) {
                        MagpieBrandMark(size: 17)
                        Text("iSnip")
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(p.inkPrimary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.leading, 78)

                    Spacer(minLength: 12)

                    HStack(spacing: 6) {
                        HeaderIconButton(
                            symbol: "arrow.clockwise",
                            isActive: false,
                            spinning: otaUpdater.phase.isBusy,
                            helpText: L10n.tr("检查更新", "Check for Updates", in: lang)
                        ) {
                            otaUpdater.checkManually()
                        }

                        HeaderIconButton(
                            symbol: "gearshape",
                            isActive: true,
                            helpText: L10n.tr("设置", "Settings", in: lang)
                        ) {
                            if !searchQuery.isEmpty {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    searchQuery = ""
                                }
                            }
                        }
                    }
                    .padding(.trailing, 18)
                }
                .frame(height: 52)

                // Row 2: Secondary Category Pill Tabs + Search Input
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        ForEach(SettingsTab.allCases) { tab in
                            SubTabPillButton(
                                title: tab.title(in: lang),
                                isSelected: trimmedSearch.isEmpty && selectedTab == tab
                            ) {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    searchQuery = ""
                                    selectedTab = tab
                                }
                            }
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 8)

                    SettingsSearchField(text: $searchQuery, lang: lang)
                        .frame(minWidth: 150, idealWidth: 208, maxWidth: 216)
                }
                .padding(.horizontal, 20)
                .frame(height: 38)

                // Row 3: Continuous White Card Content Area
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !trimmedSearch.isEmpty {
                            SettingsSearchResultsPane(
                                app: app,
                                otaUpdater: otaUpdater,
                                query: trimmedSearch,
                                recordingSlot: $recordingSlot,
                                onSelectTab: { tab in
                                    searchQuery = ""
                                    selectedTab = tab
                                },
                                onShowDingDingQR: presentDingDingQR
                            )
                        } else {
                            switch selectedTab {
                            case .general:
                                GeneralSettingsPane(app: app)
                            case .captureAndPin:
                                CaptureAndPinPane(app: app)
                            case .toolbar:
                                ToolbarVisibilityPane(app: app)
                            case .hotkeys:
                                HotkeysSettingsPane(app: app, recordingSlot: $recordingSlot)
                            case .editor:
                                EditorDefaultsPane(app: app)
                            case .ocr:
                                OCRSettingsPane(app: app)
                            case .about:
                                AboutSettingsPane(
                                    app: app,
                                    otaUpdater: otaUpdater,
                                    onShowDingDingQR: presentDingDingQR
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if showDingDingQR {
                DingDingQRModalOverlay(lang: lang) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        showDingDingQR = false
                    }
                }
                .transition(.opacity)
            }
        }
        .environment(\.appLanguage, lang)
        .frame(minWidth: 860, idealWidth: 880, maxWidth: .infinity, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
        .background(p.canvasBg)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: recordingSlot) { _, newSlot in
            app.hotkeyManager.setSuspended(newSlot != nil)
        }
        .onDisappear {
            recordingSlot = nil
            app.hotkeyManager.setSuspended(false)
        }
    }
}

private struct DingDingServiceSupportRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let lang: AppLanguage
    let onShowQR: () -> Void
    @State private var isLinkHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tr("服务支持", "Service Provider", in: lang))
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(p.inkPrimary)

                Button(action: onShowQR) {
                    HStack(spacing: 3.5) {
                        if lang.isEnglish {
                            HStack(spacing: 0) {
                                Text("Powered by ")
                                    .foregroundStyle(isLinkHovered ? p.inkPrimary : p.inkSecondary)
                                Text("【叮叮提醒】")
                                    .fontWeight(.medium)
                                    .foregroundStyle(p.inkPrimary)
                                Text(" WeChat Mini Program")
                                    .foregroundStyle(isLinkHovered ? p.inkPrimary : p.inkSecondary)
                            }
                            .font(.system(size: 12))
                        } else {
                            HStack(spacing: 0) {
                                Text("本程序由")
                                    .foregroundStyle(isLinkHovered ? p.inkPrimary : p.inkSecondary)
                                Text("【叮叮提醒】")
                                    .fontWeight(.medium)
                                    .foregroundStyle(p.inkPrimary)
                                Text("微信小程序提供服务")
                                    .foregroundStyle(isLinkHovered ? p.inkPrimary : p.inkSecondary)
                            }
                            .font(.system(size: 12))
                        }
                        Image(systemName: "qrcode")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isLinkHovered ? p.inkPrimary : p.inkTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isLinkHovered = $0 }
                .help(L10n.tr("点击查看【叮叮提醒】微信小程序码", "Click to view 【叮叮提醒】 WeChat Mini Program QR code", in: lang))
            }

            Spacer(minLength: 14)

            MagpieTextAction(L10n.tr("小程序码", "Show QR Code", in: lang), prominent: true) {
                onShowQR()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12.5)
    }
}

private enum DingDingMiniProgramQRLoader {
    static func bundledImage() -> NSImage? {
        if let url = Bundle.main.url(forResource: "dingding-mp-qr", withExtension: "jpg"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let devURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Assets/dingding-mp-qr.jpg")
        if let img = NSImage(contentsOf: devURL) {
            return img
        }
        return nil
    }

    static func fetchRemoteImage() async -> NSImage? {
        struct Envelope: Decodable {
            struct Payload: Decodable { let qrcode: String }
            let code: Int
            let data: Payload?
        }
        for endpoint in [
            "https://dingding.yinso.com/mp/api/desktop/mp_qrcode",
            "https://dingding.llkan.com/mp/api/desktop/mp_qrcode"
        ] {
            guard let url = URL(string: endpoint) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let env = try? JSONDecoder().decode(Envelope.self, from: data),
                  env.code == 0,
                  let dataURI = env.data?.qrcode,
                  let comma = dataURI.firstIndex(of: ","),
                  let raw = Data(base64Encoded: String(dataURI[dataURI.index(after: comma)...])),
                  let img = NSImage(data: raw) else {
                continue
            }
            return img
        }
        return nil
    }
}

private struct DingDingQRModalOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    let lang: AppLanguage
    let onClose: () -> Void
    @State private var qrImage: NSImage? = DingDingMiniProgramQRLoader.bundledImage()
    @State private var loadFailed = false
    @State private var closeHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        ZStack {
            Color.black.opacity(colorScheme == .dark ? 0.52 : 0.24)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)

            VStack(spacing: 14) {
                HStack(alignment: .center) {
                    Text("叮叮提醒")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(p.inkPrimary)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(closeHovered ? p.inkPrimary : p.inkSecondary)
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(closeHovered ? p.segmentedTrack : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { closeHovered = $0 }
                    .keyboardShortcut(.cancelAction)
                }

                Text(L10n.tr(
                    "微信扫一扫，打开【叮叮提醒】小程序",
                    "Scan with WeChat to open 【叮叮提醒】 Mini Program",
                    in: lang
                ))
                .font(.system(size: 12))
                .foregroundStyle(p.inkSecondary)
                .multilineTextAlignment(.center)

                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                        )

                    if let qrImage {
                        Image(nsImage: qrImage)
                            .resizable()
                            .interpolation(.high)
                            .antialiased(true)
                            .frame(width: 184, height: 184)
                    } else if loadFailed {
                        Text(L10n.tr("二维码加载失败，请稍后重试", "Failed to load QR code", in: lang))
                            .font(.system(size: 12))
                            .foregroundStyle(Color.gray)
                            .padding(16)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 204, height: 204)

                HStack(spacing: 8) {
                    Text(L10n.tr("微信搜索：叮叮提醒", "WeChat Search: 叮叮提醒", in: lang))
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.inkTertiary)
                    Text("·")
                        .foregroundStyle(p.inkTertiary)
                    MagpieTextAction(L10n.tr("访问官网 ↗", "Website ↗", in: lang)) {
                        NSWorkspace.shared.open(dingDingServiceURL)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 14)
            .frame(width: 288)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(p.cardBg)
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 22, x: 0, y: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(p.cardBorder, lineWidth: 1)
            )
            .task {
                if qrImage == nil {
                    if let remote = await DingDingMiniProgramQRLoader.fetchRemoteImage() {
                        qrImage = remote
                    } else {
                        loadFailed = true
                    }
                }
            }
        }
    }
}

// MARK: - Header & Sub-Navigation Controls

private struct HeaderIconButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    let isActive: Bool
    var spinning: Bool = false
    let helpText: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive || isHovered ? p.inkPrimary : p.inkSecondary)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .animation(spinning ? .linear(duration: 0.85).repeatForever(autoreverses: false) : .default, value: spinning)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isActive ? p.navActivePill : (isHovered ? p.navHoverPill : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

private struct SubTabPillButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? p.inkPrimary : (isHovered ? p.inkPrimary : p.inkSecondary))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .fill(isSelected ? p.navActivePill : (isHovered ? p.navHoverPill : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SettingsSearchField: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    let lang: AppLanguage
    @FocusState private var isFocused: Bool

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let placeholder = L10n.tr("查找设置", "Search settings", in: lang)
        HStack(spacing: 6) {
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(p.inkTertiary))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(p.inkPrimary)
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(p.inkTertiary)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("清空搜索", "Clear search", in: lang))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(p.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isFocused ? p.focusBorder : p.cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - 1. General (通用 / General)

private struct GeneralSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled
    @State private var hasScreenCapture = ScreenCaptureService.hasScreenCapturePermission()
    @State private var hasAccessibility = AccessibilityService.hasPermission()

    private func syncSystemStates() {
        hasScreenCapture = ScreenCaptureService.hasScreenCapturePermission()
        hasAccessibility = AccessibilityService.hasPermission()
        let actualLaunch = LaunchAtLoginManager.isEnabled
        launchAtLogin = actualLaunch
        if app.config.autoStart != actualLaunch {
            app.updateConfig { $0.autoStart = actualLaunch }
        }
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        MagpieCard {
            MagpieSettingRow(title: L10n.tr("开机自动启动", "Launch at Login", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { launchAtLogin },
                        set: { val in
                            if LaunchAtLoginManager.setEnabled(val) {
                                launchAtLogin = val
                                app.updateConfig { $0.autoStart = val }
                            } else {
                                ToastHUD.show(
                                    L10n.tr(
                                        "无法更改登录项，请在系统设置 → 通用 → 登录项中检查",
                                        "Unable to change Login Item. Please check System Settings → General → Login Items",
                                        in: lang
                                    ),
                                    symbol: "exclamationmark.triangle.fill",
                                    tint: .systemOrange,
                                    duration: 3.0
                                )
                            }
                        }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("语言", "Language", in: lang)) {
                MagpieSegmentedPicker(
                    options: AppLanguage.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.language },
                        set: { l in app.updateConfig { $0.language = l } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("外观", "Appearance", in: lang)) {
                MagpieSegmentedPicker(
                    options: ThemeSetting.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.theme },
                        set: { t in
                            app.updateConfig { $0.theme = t }
                            app.settingsController?.refreshTheme()
                        }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("工具栏缩放", "Toolbar Scale", in: lang)) {
                MagpieSegmentedPicker(
                    options: UiScaleSetting.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.uiScale },
                        set: { s in app.updateConfig { $0.uiScale = s } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("有标注时按两次 Esc 退出", "Press Esc Twice to Cancel", in: lang),
                infoTip: L10n.tr(
                    "开启后，画布上已有标注对象时首次按 Esc 仅显示确认提示，防止误触丢失内容",
                    "When enabled, pressing Esc once shows a confirmation prompt if annotations exist, preventing accidental loss",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.confirmCancel },
                        set: { v in app.updateConfig { $0.confirmCancel = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("操作完成提示", "Completion Toast", in: lang),
                infoTip: L10n.tr(
                    "截图复制或保存完成后，在屏幕顶部短暂展示轻量化确认卡片",
                    "Briefly show a subtle confirmation toast at the top of the screen after copying or saving",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.showCompletionToast },
                        set: { v in app.updateConfig { $0.showCompletionToast = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("屏幕录制权限", "Screen Recording", in: lang),
                subtitle: hasScreenCapture ? nil : L10n.tr(
                    "截图、独立窗体捕获、页面长截图与屏幕录像依赖此系统授权",
                    "Required for area capture, window capture, scrolling longshot, and screen recording",
                    in: lang
                )
            ) {
                if hasScreenCapture {
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(p.statusOk)
                                .frame(width: 7, height: 7)
                            Text(L10n.tr("已授权", "Granted", in: lang))
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(p.inkMono)
                        }
                        MagpieTextAction(L10n.tr("打开设置", "Open Settings", in: lang)) {
                            ScreenCaptureService.openScreenCaptureSystemSettings()
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(L10n.tr("未授权", "Not Granted", in: lang))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(p.statusWarn)
                        MagpieTextAction(L10n.tr("打开设置", "Open Settings", in: lang), prominent: true) {
                            ScreenCaptureService.openScreenCaptureSystemSettings()
                        }
                        MagpieTextAction(L10n.tr("重置权限", "Reset", in: lang)) {
                            ScreenCaptureService.resetScreenCapturePermissionAndRelaunch()
                        }
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("辅助功能权限", "Accessibility", in: lang),
                infoTip: L10n.tr(
                    "仅用于页面长截图自动平滑滚轮与划词翻译读取公开选中文本",
                    "Used only for automatic scrolling longshot and reading selected text for translation",
                    in: lang
                )
            ) {
                if hasAccessibility {
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(p.statusOk)
                                .frame(width: 7, height: 7)
                            Text(L10n.tr("已授权", "Granted", in: lang))
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(p.inkMono)
                        }
                        MagpieTextAction(L10n.tr("打开设置", "Open Settings", in: lang)) {
                            AccessibilityService.openSystemSettings()
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(L10n.tr("未授权", "Not Granted", in: lang))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(p.inkSecondary)
                        MagpieTextAction(L10n.tr("授权", "Grant", in: lang), prominent: true) {
                            _ = AccessibilityService.requestPermissionPrompt()
                            hasAccessibility = AccessibilityService.hasPermission()
                        }
                        MagpieTextAction(L10n.tr("打开设置", "Open Settings", in: lang)) {
                            AccessibilityService.openSystemSettings()
                        }
                    }
                }
            }
        }
        .onAppear {
            syncSystemStates()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            syncSystemStates()
        }
    }
}

// MARK: - 2. Capture, Compression & Pin (截图 / Capture)

private struct CaptureAndPinPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let saveDirURL = OutputService.defaultSaveDirectoryURL(for: app.config)
        let saveDisplayPath = OutputService.displayPath(for: saveDirURL)

        MagpieCard {
            MagpieSettingRow(
                title: L10n.tr("智能无损压缩", "Smart Lossless Compression", in: lang),
                infoTip: L10n.tr(
                    "内置 pngquant + oxipng 双引擎管线，瞬时输出后后台原子精压，体积可缩减 60%–75%",
                    "Built-in pngquant + oxipng pipeline reduces PNG size by 60%–75% in the background without blocking output",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.smartPngCompression },
                        set: { v in app.updateConfig { $0.smartPngCompression = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("压缩档位", "Compression Level", in: lang)) {
                MagpieSegmentedPicker(
                    options: PngCompressionQualityPreset.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.pngCompressionQuality },
                        set: { q in app.updateConfig { $0.pngCompressionQuality = q } }
                    )
                )
                .disabled(!app.config.smartPngCompression)
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("压缩剪贴板图片", "Compress Clipboard Images", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.compressClipboardPng },
                        set: { v in app.updateConfig { $0.compressClipboardPng = v } }
                    )
                )
                .disabled(!app.config.smartPngCompression)
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("保存位置", "Save Location", in: lang)) {
                HStack(spacing: 6) {
                    Text(saveDisplayPath)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(p.inkMono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 260, alignment: .trailing)

                    MagpieCopyButton(value: saveDirURL.path)

                    MagpieTextAction(L10n.tr("打开", "Open", in: lang)) {
                        try? FileManager.default.createDirectory(at: saveDirURL, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(saveDirURL)
                    }

                    MagpieTextAction(L10n.tr("更改…", "Change…", in: lang)) {
                        if let chosen = OutputService.chooseSaveDirectory(initial: saveDirURL) {
                            app.updateConfig { $0.lastSaveDirectory = chosen.path }
                        }
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("每次询问保存位置", "Ask Where to Save Each Time", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.askBeforeSave },
                        set: { v in app.updateConfig { $0.askBeforeSave = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("默认格式", "Default Format", in: lang)) {
                MagpieSegmentedPicker(
                    options: ExportImageFormat.allCases.map { ($0, $0.displayName) },
                    selection: Binding(
                        get: { app.config.lastSaveFormat },
                        set: { f in app.updateConfig { $0.lastSaveFormat = f } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("文件命名", "Filename Format", in: lang)) {
                MagpieSegmentedPicker(
                    options: NameStyle.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.nameStyle },
                        set: { s in app.updateConfig { $0.nameStyle = s } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("自动识别窗口", "Snap to Windows", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.windowSnap },
                        set: { v in app.updateConfig { $0.windowSnap = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("页面长截图自动翻页", "Auto-Scroll Longshot", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.longshotAutoScroll },
                        set: { v in app.updateConfig { $0.longshotAutoScroll = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("长截图翻页速度", "Longshot Scroll Speed", in: lang)) {
                MagpieSegmentedPicker(
                    options: LongshotScrollSpeed.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.longshotScrollSpeed },
                        set: { s in app.updateConfig { $0.longshotScrollSpeed = s } }
                    )
                )
                .disabled(!app.config.longshotAutoScroll)
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("长截图高度上限", "Max Longshot Height", in: lang)) {
                MagpieStepperPill(
                    displayValue: "\(app.config.longshotMaxHeight) px",
                    canDecrement: app.config.longshotMaxHeight > 5000,
                    canIncrement: app.config.longshotMaxHeight < 60000,
                    onDecrement: {
                        app.updateConfig { $0.longshotMaxHeight = max(5000, $0.longshotMaxHeight - 5000) }
                    },
                    onIncrement: {
                        app.updateConfig { $0.longshotMaxHeight = min(60000, $0.longshotMaxHeight + 5000) }
                    }
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("贴图初始位置", "Initial Pin Position", in: lang)) {
                MagpieSegmentedPicker(
                    options: PinPosition.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.pinPosition },
                        set: { pos in app.updateConfig { $0.pinPosition = pos } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("贴图显示边框", "Show Pin Border", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.pinBorder },
                        set: { b in app.updateConfig { $0.pinBorder = b } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("贴图数量上限", "Max Active Pins", in: lang)) {
                MagpieStepperPill(
                    displayValue: lang.isEnglish ? "\(app.config.pinMaxCount) pins" : "\(app.config.pinMaxCount) 张",
                    canDecrement: app.config.pinMaxCount > 5,
                    canIncrement: app.config.pinMaxCount < 50,
                    onDecrement: {
                        app.updateConfig { $0.pinMaxCount = max(5, $0.pinMaxCount - 5) }
                    },
                    onIncrement: {
                        app.updateConfig { $0.pinMaxCount = min(50, $0.pinMaxCount + 5) }
                    }
                )
            }

            MagpieRowDivider()
            MagpieSectionGroupRow(
                title: L10n.tr("屏幕录像", "Screen Recording", in: lang),
                trailingText: app.config.hotkeys.recordCapture.displayString(in: lang)
            )

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("录屏默认格式", "Recording Format", in: lang),
                infoTip: L10n.tr(
                    "MP4 (H.264) 通用性最佳；MOV (HEVC) 体积更小且独立窗口录制原生保留透明圆角；GIF 适合轻量动图",
                    "MP4 (H.264) for universal playback; MOV (HEVC) for compact files & transparent rounded corners on isolated windows; GIF for looping clips",
                    in: lang
                )
            ) {
                MagpieSegmentedPicker(
                    options: RecordingFormat.allCases.map { ($0, $0.displayName) },
                    selection: Binding(
                        get: { app.config.recording.format },
                        set: { fmt in app.updateConfig { $0.recording.format = fmt } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("录屏帧率", "Frame Rate", in: lang)) {
                MagpieSegmentedPicker(
                    options: RecordingFrameRate.allCases.map { ($0, $0.title) },
                    selection: Binding(
                        get: { app.config.recording.frameRate },
                        set: { fps in app.updateConfig { $0.recording.frameRate = fps } }
                    )
                )
                .disabled(!app.config.recording.format.supportsAudio)
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("录屏画质", "Video Quality", in: lang)) {
                MagpieSegmentedPicker(
                    options: RecordingQuality.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.recording.quality },
                        set: { q in app.updateConfig { $0.recording.quality = q } }
                    )
                )
                .disabled(!app.config.recording.format.supportsAudio)
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("录制系统声音", "Record System Audio", in: lang),
                infoTip: L10n.tr(
                    "通过 ScreenCaptureKit 免驱动原生捕获桌面音频（支持 MP4 / MOV）",
                    "Driver-free desktop audio loopback via ScreenCaptureKit (MP4 / MOV)",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.recording.captureSystemAudio },
                        set: { v in app.updateConfig { $0.recording.captureSystemAudio = v } }
                    )
                )
                .disabled(!app.config.recording.format.supportsAudio)
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("录制麦克风", "Record Microphone", in: lang),
                infoTip: L10n.tr(
                    "可与系统声音同时开启并自动软限幅混音为单条通用立体声轨（支持 MP4 / MOV）",
                    "Can be combined with System Audio into a single universal stereo track (MP4 / MOV)",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.recording.captureMicrophone },
                        set: { v in app.updateConfig { $0.recording.captureMicrophone = v } }
                    )
                )
                .disabled(!app.config.recording.format.supportsAudio)
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("录屏显示鼠标光标", "Show Mouse Cursor", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.recording.showCursor },
                        set: { v in app.updateConfig { $0.recording.showCursor = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("高亮鼠标点击", "Highlight Mouse Clicks", in: lang),
                infoTip: L10n.tr(
                    "教程演示时在点击处呈现波纹反馈（左键珊瑚红、右键蔚蓝），无需开启辅助功能权限",
                    "Shows subtle click ripples in recordings (coral for left-click, blue for right-click) without requiring Accessibility permission",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.recording.highlightClicks },
                        set: { v in app.updateConfig { $0.recording.highlightClicks = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("开录前倒计时", "Start Countdown", in: lang)) {
                MagpieSegmentedPicker(
                    options: RecordingCountdown.allCases.map { ($0, $0.title(in: lang)) },
                    selection: Binding(
                        get: { app.config.recording.countdown },
                        set: { c in app.updateConfig { $0.recording.countdown = c } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("录屏完成后复制文件到剪贴板", "Copy Recording to Clipboard", in: lang),
                infoTip: L10n.tr(
                    "开启后录制完成可直接在聊天窗口或访达中按 ⌘V 粘贴视频/GIF 文件",
                    "Allows pressing ⌘V right after recording to paste the MP4/GIF file into chat apps or Finder",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.recording.copyFileToClipboard },
                        set: { v in app.updateConfig { $0.recording.copyFileToClipboard = v } }
                    )
                )
            }
        }
    }
}

// MARK: - 3. Toolbar Visibility (工具栏 / Toolbar)

private struct ToolbarVisibilityPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let totalSlots = ToolbarSlot.allOrdered.count
        let visibleSlots = ToolbarSlot.allOrdered.filter { app.config.toolbar.isVisible($0) }.count

        MagpieCard {
            MagpieSettingRow(
                title: L10n.tr("悬浮工具栏槽位", "Floating Toolbar Items", in: lang),
                subtitle: L10n.tr(
                    "当前显示 \(visibleSlots) / \(totalSlots) 项",
                    "Showing \(visibleSlots) of \(totalSlots) items",
                    in: lang
                )
            ) {
                MagpieTextAction(L10n.tr("全部显示", "Show All", in: lang), prominent: visibleSlots < totalSlots) {
                    app.updateConfig { $0.toolbar.hidden.removeAll() }
                }
                .disabled(visibleSlots == totalSlots)
            }

            ForEach(ToolbarGroup.allCases, id: \.rawValue) { group in
                let state = app.config.toolbar.groupState(group)
                MagpieRowDivider()

                VStack(alignment: .leading, spacing: 11) {
                    HStack(alignment: .center) {
                        Text(group.title(in: lang))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(p.inkPrimary)

                        Text("\(app.config.toolbar.visibleCount(in: group))/\(group.slots.count)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(p.inkTertiary)

                        Spacer()

                        MagpieBooleanSwitch(
                            isOn: Binding(
                                get: { state != .none },
                                set: { turnOn in
                                    app.updateConfig { $0.toolbar.setGroupVisible(group, turnOn) }
                                }
                            ),
                            offLabel: L10n.tr("全隐", "Hide", in: lang),
                            onLabel: L10n.tr("显示", "Show", in: lang)
                        )
                    }

                    LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
                        ForEach(group.slots, id: \.key) { slot in
                            ToolbarSlotChip(
                                label: slot.label(in: lang),
                                isVisible: app.config.toolbar.isVisible(slot)
                            ) {
                                let cur = app.config.toolbar.isVisible(slot)
                                app.updateConfig { $0.toolbar.setVisible(slot, !cur) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
    }
}

private struct ToolbarSlotChip: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let isVisible: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isVisible ? "checkmark" : "plus")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isVisible ? p.inkPrimary : p.inkTertiary)
                Text(label)
                    .font(.system(size: 12, weight: isVisible ? .medium : .regular))
                    .foregroundStyle(isVisible ? p.inkPrimary : p.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(isVisible ? p.segmentedThumb : p.segmentedTrack.opacity(isHovered ? 1.0 : 0.65))
                    .shadow(
                        color: .black.opacity(isVisible ? (p.isDark ? 0.22 : 0.04) : 0),
                        radius: 1.5,
                        x: 0,
                        y: 0.5
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(
                        isVisible ? p.segmentedThumbBorder : (isHovered ? p.cardBorder : Color.clear),
                        lineWidth: 0.85
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 4. Hotkeys (快捷键 / Shortcuts)

private struct HotkeysSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @Binding var recordingSlot: String?

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let conflicts = app.config.hotkeyConflicts(in: lang) + app.hotkeyRegistrationErrors

        VStack(alignment: .leading, spacing: 12) {
            if !conflicts.isEmpty {
                MagpieCard(cornerRadius: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(conflicts, id: \.self) { msg in
                            HStack(spacing: 7) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(p.statusWarn)
                                Text(msg)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(p.statusWarn)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }

            MagpieCard {
                MagpieSettingRow(
                    title: L10n.tr("快捷键绑定", "Keyboard Shortcuts", in: lang),
                    subtitle: L10n.tr(
                        "点击右侧键位录制新组合键或鼠标中键/侧键，按 Esc 取消录制",
                        "Click a shortcut pill to record a new key combination or extra mouse button; press Esc to cancel",
                        in: lang
                    )
                ) {
                    MagpieTextAction(L10n.tr("恢复默认", "Reset Defaults", in: lang)) {
                        recordingSlot = nil
                        app.updateConfig {
                            $0.hotkeys = HotkeyConfig()
                            $0.toolKeys = ToolKeysConfig()
                        }
                    }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("全局热键", "Global Shortcuts", in: lang),
                    trailingText: L10n.tr("系统级常驻响应", "Always active", in: lang)
                )

                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("开始截图", "Capture Area", in: lang), slotID: "global.screenshot", binding: app.config.hotkeys.screenshot, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.screenshot = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("独立窗体截图", "Capture Window", in: lang), slotID: "global.windowCapture", binding: app.config.hotkeys.windowCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.windowCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("页面长截图", "Scrolling Capture", in: lang), slotID: "global.longshotCapture", binding: app.config.hotkeys.longshotCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.longshotCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("屏幕录像", "Record Screen", in: lang), slotID: "global.recordCapture", binding: app.config.hotkeys.recordCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.recordCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("独立窗体录像", "Record Window", in: lang), slotID: "global.windowRecordCapture", binding: app.config.hotkeys.windowRecordCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.windowRecordCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("截图识字", "Capture & OCR", in: lang), slotID: "global.ocrCapture", binding: app.config.hotkeys.ocrCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.ocrCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("划词翻译", "Translate Selection", in: lang), slotID: "global.translateSelection", binding: app.config.hotkeys.translateSelection, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.translateSelection = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("截图翻译", "Capture & Translate", in: lang), slotID: "global.translateCapture", binding: app.config.hotkeys.translateCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.translateCapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("剪贴板贴图", "Pin from Clipboard", in: lang), slotID: "global.pin", binding: app.config.hotkeys.pin, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.pin = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("切换贴图边框", "Toggle Pin Borders", in: lang), slotID: "global.pinBorder", binding: app.config.hotkeys.pinBorderToggle, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.pinBorderToggle = b }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("截图会话内", "In-Capture", in: lang),
                    trailingText: L10n.tr("框选期间生效", "During selection", in: lang)
                )

                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("重新抓屏", "Recapture Screen", in: lang), slotID: "ov.recapture", binding: app.config.hotkeys.recapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.recapture = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("进入长截图", "Enter Longshot", in: lang), slotID: "ov.longshot", binding: app.config.hotkeys.longshot, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.longshot = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("进入屏幕录像", "Record Selection", in: lang), slotID: "ov.record", binding: app.config.hotkeys.record, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.record = b }
                }
                MagpieRowDivider()
                HotkeyRow(title: L10n.tr("选区 OCR 识字", "Selection OCR", in: lang), slotID: "ov.ocr", binding: app.config.hotkeys.ocr, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.ocr = b }
                }

                MagpieRowDivider()
                MagpieSectionGroupRow(
                    title: L10n.tr("标注工具切换", "Annotation Tools", in: lang),
                    trailingText: L10n.tr("默认数字键 1–0", "Digits 1–0 by default", in: lang)
                )

                ForEach(AnnotationTool.allOrdered, id: \.rawValue) { tool in
                    MagpieRowDivider()
                    HotkeyRow(
                        title: tool.shortLabel(in: lang),
                        slotID: "tool.\(tool.rawValue)",
                        binding: app.config.toolKeys.binding(for: tool),
                        recordingSlot: $recordingSlot,
                        hotkeyManager: app.hotkeyManager
                    ) { b in
                        app.updateConfig { $0.toolKeys.setBinding(b, for: tool) }
                    }
                }
            }
        }
    }
}

private struct HotkeyRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    let title: String
    var subtitle: String? = nil
    let slotID: String
    let binding: HotkeyBinding
    @Binding var recordingSlot: String?
    var hotkeyManager: GlobalHotkeyManager? = nil
    let onUpdate: (HotkeyBinding) -> Void

    @State private var eventMonitor: Any?
    @State private var isHovered = false

    private var isRecording: Bool { recordingSlot == slotID }
    private var isGlobalSlot: Bool { slotID.hasPrefix("global.") || slotID.hasPrefix("s.global.") }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        MagpieSettingRow(title: title, subtitle: subtitle) {
            HStack(spacing: 8) {
                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                } label: {
                    Text(isRecording ? L10n.tr("按下快捷键…", "Press shortcut…", in: lang) : binding.displayString(in: lang))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(isRecording ? p.inkPrimary : (binding.isUnbound ? p.inkTertiary : p.inkMono))
                        .padding(.horizontal, 12)
                        .frame(minWidth: 112, minHeight: 27)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(isRecording ? p.segmentedThumb : (isHovered ? p.segmentedThumb : p.segmentedTrack))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .strokeBorder(
                                    isRecording ? p.inkPrimary : (isHovered ? p.segmentedThumbBorder : Color.clear),
                                    lineWidth: isRecording ? 1.2 : 0.85
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }

                if !binding.isUnbound {
                    Button {
                        stopRecording()
                        onUpdate(.unbound)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(p.inkTertiary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("清除快捷键", "Clear shortcut", in: lang))
                } else {
                    Spacer().frame(width: 20)
                }
            }
        }
        .onChange(of: recordingSlot) { _, newValue in
            if newValue != slotID, let m = eventMonitor {
                NSEvent.removeMonitor(m)
                eventMonitor = nil
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        recordingSlot = slotID
        (hotkeyManager ?? GlobalHotkeyManager.shared)?.setSuspended(true)
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
        let mask: NSEvent.EventTypeMask = isGlobalSlot ? [.keyDown, .otherMouseDown] : [.keyDown]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { ev in
            if isGlobalSlot, ev.type == .otherMouseDown, let mb = MouseExtraButton(rawValue: ev.buttonNumber) {
                stopRecording()
                onUpdate(HotkeyBinding(keyCode: nil, modifiers: [], mouseButton: mb))
                return nil
            }
            if ev.type == .keyDown {
                let kc = Int(ev.keyCode)
                if kc == kVK_Escape {
                    stopRecording()
                    return nil
                }
                let mods = HotkeyModifiers.fromNSEventFlags(ev.modifierFlags.intersection(.deviceIndependentFlagsMask))
                if mods.isEmptyModifiers && (kc == kVK_Delete || kc == kVK_ForwardDelete) {
                    stopRecording()
                    onUpdate(.unbound)
                    return nil
                }
                if isGlobalSlot && mods.isEmptyModifiers && !KeyCodeLabels.isFunctionKey(kc) {
                    stopRecording()
                    ToastHUD.show(
                        L10n.tr(
                            "全局热键需包含修饰键（⌘/⌥/⌃/⇧）或使用 F1–F20",
                            "Global shortcuts require a modifier (⌘/⌥/⌃/⇧) or F1–F20",
                            in: lang
                        ),
                        symbol: "exclamationmark.triangle.fill",
                        tint: .systemOrange,
                        duration: 2.6
                    )
                    return nil
                }
                stopRecording()
                onUpdate(HotkeyBinding(keyCode: kc, modifiers: mods, mouseButton: nil))
                return nil
            }
            return ev
        }
    }

    private func stopRecording() {
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
        if recordingSlot == slotID {
            recordingSlot = nil
            (hotkeyManager ?? GlobalHotkeyManager.shared)?.setSuspended(false)
        }
    }
}

// MARK: - 5. Editor Defaults (标注 / Annotation)

private struct EditorDefaultsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController

    private func swiftUIColor(_ c: RGBAColor) -> Color {
        Color(.sRGB, red: Double(c.r) / 255.0, green: Double(c.g) / 255.0, blue: Double(c.b) / 255.0, opacity: 1.0)
    }

    private func rgbaFromNSColor(_ ns: NSColor) -> RGBAColor {
        let conv = ns.usingColorSpace(.sRGB) ?? ns
        return RGBAColor(
            r: UInt8(max(0, min(255, Int((conv.redComponent * 255.0).rounded())))),
            g: UInt8(max(0, min(255, Int((conv.greenComponent * 255.0).rounded())))),
            b: UInt8(max(0, min(255, Int((conv.blueComponent * 255.0).rounded()))))
        )
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let swatches = app.config.swatchColors.isEmpty ? ColorPalette.defaultSwatches : app.config.swatchColors
        let clampedActiveIdx = max(0, min(swatches.count - 1, app.config.activeColorIndex))
        let activeRGB = swatches[clampedActiveIdx]
        let activeLum = (0.299 * Double(activeRGB.r) + 0.587 * Double(activeRGB.g) + 0.114 * Double(activeRGB.b)) / 255.0
        let needsDarkPreview = activeLum > 0.80

        MagpieCard {
            MagpieSettingRow(title: L10n.tr("线宽", "Stroke Width", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(
                        value: Binding(
                            get: { app.config.defaultLineWidth },
                            set: { v in app.updateConfig { $0.defaultLineWidth = v.rounded() } }
                        ),
                        in: 1...20,
                        step: 1
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultLineWidth)) px")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("模糊强度", "Blur Radius", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(
                        value: Binding(
                            get: { app.config.defaultBlurRadius },
                            set: { v in app.updateConfig { $0.defaultBlurRadius = (v / 2.0).rounded() * 2.0 } }
                        ),
                        in: 4...48,
                        step: 2
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultBlurRadius)) px")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("默认字号", "Default Font Size", in: lang)) {
                HStack(spacing: 14) {
                    MagpieSlider(
                        value: Binding(
                            get: { app.config.defaultFontSize },
                            set: { v in app.updateConfig { $0.defaultFontSize = (v / 2.0).rounded() * 2.0 } }
                        ),
                        in: 12...72,
                        step: 2
                    )
                    .frame(width: 210)

                    Text("\(Int(app.config.defaultFontSize)) pt")
                        .font(.system(size: 12.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(p.inkMono)
                        .frame(width: 52, alignment: .trailing)
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("实心填充", "Solid Fill", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.defaultFillEnabled },
                        set: { v in app.updateConfig { $0.defaultFillEnabled = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("预设调色板", "Color Presets", in: lang),
                subtitle: L10n.tr(
                    "选中色槽后可通过右侧取色器自定义对应预设色",
                    "Select a preset slot, then use the color well on the right to customize it",
                    in: lang
                )
            ) {
                HStack(spacing: 14) {
                    HStack(spacing: 11) {
                        ForEach(0..<ColorPalette.swatchCount, id: \.self) { idx in
                            let c = idx < app.config.swatchColors.count ? app.config.swatchColors[idx] : ColorPalette.defaultSwatches[idx]
                            let isActive = (clampedActiveIdx == idx)
                            let lum = (0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)) / 255.0

                            Button {
                                app.updateConfig { $0.activeColorIndex = idx }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(swiftUIColor(c))
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    Color.primary.opacity(lum > 0.80 ? 0.24 : 0.15),
                                                    lineWidth: 1
                                                )
                                        )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(p.inkPrimary, lineWidth: isActive ? 1.8 : 0)
                                                .padding(-3.2)
                                        )

                                    if isActive {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(lum > 0.68 ? Color.black.opacity(0.82) : Color.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Rectangle()
                        .fill(p.cardBorder)
                        .frame(width: 1, height: 16)

                    HStack(spacing: 6) {
                        Text(activeRGB.hexString)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(p.inkMono)

                        ColorPicker("", selection: Binding(
                            get: { swiftUIColor(activeRGB) },
                            set: { newCol in
                                let ns = NSColor(newCol)
                                let rgba = rgbaFromNSColor(ns)
                                app.updateConfig {
                                    if clampedActiveIdx < $0.swatchColors.count {
                                        $0.swatchColors[clampedActiveIdx] = rgba
                                    }
                                }
                            }
                        ), supportsOpacity: false)
                        .labelsHidden()
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("标注样式预览", "Style Preview", in: lang)) {
                HStack(spacing: 14) {
                    HStack(spacing: 14) {
                        Group {
                            if app.config.defaultFillEnabled {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(swiftUIColor(activeRGB))
                            } else {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        swiftUIColor(activeRGB),
                                        lineWidth: max(1.5, min(7, app.config.defaultLineWidth * 0.6))
                                    )
                            }
                        }
                        .frame(width: 44, height: 22)

                        Capsule()
                            .fill(swiftUIColor(activeRGB))
                            .frame(width: 60, height: max(2, min(14, app.config.defaultLineWidth)))

                        Text(L10n.tr("Aa 预览", "Aa Preview", in: lang))
                            .font(.system(size: max(12, min(20, app.config.defaultFontSize * 0.64)), weight: .semibold))
                            .foregroundStyle(swiftUIColor(activeRGB))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(needsDarkPreview ? Color(white: 0.16) : p.subtleSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .strokeBorder(p.cardBorder, lineWidth: 1)
                    )

                    MagpieTextAction(L10n.tr("恢复默认", "Reset Defaults", in: lang)) {
                        app.updateConfig {
                            $0.swatchColors = ColorPalette.defaultSwatches
                            $0.activeColorIndex = 1
                            $0.defaultLineWidth = 2.0
                            $0.defaultBlurRadius = 16.0
                            $0.defaultFontSize = 24.0
                            $0.defaultFillEnabled = false
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 6. OCR & Translation (OCR 与翻译 / OCR & Translate)

private struct OCRSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)

        MagpieCard {
            MagpieSettingRow(
                title: L10n.tr("默认识别语言", "Recognition Language", in: lang),
                subtitle: L10n.tr(
                    "使用 macOS Vision 本地离线识别引擎，所有图像均不上传云端",
                    "Powered by on-device Apple Vision OCR; images never leave your Mac",
                    in: lang
                )
            ) {
                MagpieMenuPicker(
                    L10n.tr("默认识别语言", "Recognition Language", in: lang),
                    options: OcrConfig.supportedOptions(in: lang).map { ($0.tag, $0.label) },
                    selection: Binding(
                        get: { app.config.ocr.language },
                        set: { newLang in
                            app.updateConfig { $0.ocr.language = newLang }
                            OCRWorkerClient.shared.scheduleBackgroundPrewarm(languagePreference: newLang)
                        }
                    ),
                    minWidth: 132
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("自动复制识别结果", "Auto-Copy Result", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.ocr.autoCopy },
                        set: { ac in app.updateConfig { $0.ocr.autoCopy = ac } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("合并段落换行", "Merge Line Breaks", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.ocr.mergeLineBreaks },
                        set: { mb in app.updateConfig { $0.ocr.mergeLineBreaks = mb } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("识别二维码与条码", "Detect QR & Barcodes", in: lang)) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.ocr.detectBarcodes },
                        set: { db in app.updateConfig { $0.ocr.detectBarcodes = db } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("快捷文字识别", "Quick OCR", in: lang)) {
                HStack(spacing: 6) {
                    Button(L10n.tr("框选识字", "Capture Area", in: lang)) {
                        app.settingsController?.hide()
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            app.triggerDirectOCRCapture()
                        }
                    }
                    .buttonStyle(MagpiePillButtonStyle(role: .bordered, compact: true))

                    Button(L10n.tr("剪贴板识字", "From Clipboard", in: lang)) {
                        app.triggerOCRFromClipboard()
                    }
                    .buttonStyle(MagpiePillButtonStyle(role: .bordered, compact: true))

                    Button(L10n.tr("选择图片…", "Choose Image…", in: lang)) {
                        app.triggerOCRFromFile()
                    }
                    .buttonStyle(MagpiePillButtonStyle(role: .bordered, compact: true))
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("翻译目标语言", "Target Language", in: lang),
                subtitle: L10n.tr(
                    "使用 macOS 15+ 系统 Translation 框架，无需配置 API Key",
                    "Uses built-in macOS 15+ Translation framework; no API key required",
                    in: lang
                )
            ) {
                MagpieMenuPicker(
                    L10n.tr("目标语言", "Target Language", in: lang),
                    options: TranslationConfig.languageOptions.map { ($0.tag, $0.label) },
                    selection: Binding(
                        get: { app.config.translation.targetLanguage },
                        set: { language in app.updateConfig { $0.translation.targetLanguage = language } }
                    ),
                    minWidth: 132
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("划词后显示翻译按钮", "Show Floating Translate Button", in: lang),
                subtitle: L10n.tr(
                    "仅读取应用公开选中文字，不模拟复制或改写剪贴板；无法取词处请用截图翻译",
                    "Reads accessible selection without touching the clipboard; use Capture & Translate for unsupported apps",
                    in: lang
                ),
                infoTip: L10n.tr("需要辅助功能权限", "Requires Accessibility permission", in: lang)
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.translation.showSelectionButton },
                        set: { enabled in app.updateConfig { $0.translation.showSelectionButton = enabled } }
                    )
                )
            }

            MagpieRowDivider()

            let selKey = app.config.hotkeys.translateSelection.displayString(in: lang)
            let capKey = app.config.hotkeys.translateCapture.displayString(in: lang)
            MagpieSettingRow(
                title: L10n.tr("快捷翻译入口", "Translation Shortcuts", in: lang),
                subtitle: L10n.tr(
                    "划词翻译 \(selKey)  ·  截图翻译 \(capKey)",
                    "Selection \(selKey)  ·  Capture \(capKey)",
                    in: lang
                )
            ) {
                HStack(spacing: 10) {
                    Text("\(selKey) / \(capKey)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(p.inkMono)

                    Button(L10n.tr("截图翻译", "Capture & Translate", in: lang)) {
                        app.settingsController?.hide()
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            app.triggerOCRTranslation()
                        }
                    }
                    .buttonStyle(MagpiePillButtonStyle(role: .bordered, compact: true))
                }
            }
        }
    }
}

// MARK: - 7. About (关于 / About)

private struct AboutSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @ObservedObject var otaUpdater: OTAUpdateManager
    let onShowDingDingQR: () -> Void

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let repoURL = URL(string: "https://github.com/zzusec/isnip")!
        let availableRelease = otaUpdater.phase.associatedRelease ?? otaUpdater.availableRelease
        let subText: String = {
            switch otaUpdater.phase {
            case .checking:
                return L10n.tr("正在检查更新…", "Checking for updates…", in: lang)
            case .downloading(_, let progress, _, let total):
                if total > 0 {
                    let pct = Int((progress * 100.0).rounded())
                    return L10n.tr("正在下载更新（\(pct)%）…", "Downloading update (\(pct)%)…", in: lang)
                }
                return L10n.tr("正在下载更新…", "Downloading update…", in: lang)
            case .verifying:
                return L10n.tr("正在校验更新包…", "Verifying update…", in: lang)
            case .installing:
                return L10n.tr("正在安装更新…", "Installing update…", in: lang)
            case .ready(let rel):
                return L10n.tr("发现新版本 v\(rel.version)", "New version v\(rel.version) available", in: lang)
            case .failed(_, let msg):
                if let rel = availableRelease {
                    return L10n.tr("发现新版本 v\(rel.version)（\(msg)）", "v\(rel.version) available (\(msg))", in: lang)
                }
                return L10n.tr("检查失败：\(msg)", "Update check failed: \(msg)", in: lang)
            case .idle:
                if let rel = availableRelease {
                    return L10n.tr("发现新版本 v\(rel.version)", "New version v\(rel.version) available", in: lang)
                }
                switch otaUpdater.lastCheckOutcome {
                case .upToDate:
                    return L10n.tr("已是最新版本", "Up to date", in: lang)
                case .failed(let msg):
                    return L10n.tr("检查失败：\(msg)", "Update check failed: \(msg)", in: lang)
                case .none:
                    return ""
                }
            }
        }()

        MagpieCard {
            MagpieSettingRow(
                title: L10n.tr("版本", "Version", in: lang),
                subtitle: subText.isEmpty ? nil : subText
            ) {
                HStack(spacing: 12) {
                    Text(UpdateChecker.currentVersion)
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .foregroundStyle(p.inkMono)

                    if case .checking = otaUpdater.phase {
                        MagpieTextAction(L10n.tr("检查中…", "Checking…", in: lang)) {}
                            .disabled(true)
                    } else if otaUpdater.phase.isBusy {
                        MagpieTextAction(L10n.tr("查看进度", "View Progress", in: lang), prominent: true) {
                            otaUpdater.checkManually()
                        }
                    } else if let rel = availableRelease {
                        MagpieTextAction(L10n.tr("更新至 v\(rel.version)", "Update to v\(rel.version)", in: lang), prominent: true) {
                            otaUpdater.presentAvailableUpdate()
                        }
                    } else {
                        MagpieTextAction(L10n.tr("检查更新", "Check for Updates", in: lang)) {
                            otaUpdater.checkManually()
                        }
                    }
                }
            }

            MagpieRowDivider()

            MagpieSettingRow(
                title: L10n.tr("自动更新检查", "Automatic Update Check", in: lang),
                infoTip: L10n.tr(
                    "启动与后台定期静默检查新版本，发现更新时自动提醒并支持应用内一键升级",
                    "Checks for new releases automatically in the background and prompts for one-click in-app updates",
                    in: lang
                )
            ) {
                MagpieBooleanSwitch(
                    isOn: Binding(
                        get: { app.config.autoCheckUpdate },
                        set: { v in app.updateConfig { $0.autoCheckUpdate = v } }
                    )
                )
            }

            MagpieRowDivider()

            MagpieSettingRow(title: L10n.tr("下载源", "Repository", in: lang)) {
                HStack(spacing: 10) {
                    Text("github.com/zzusec/isnip")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(p.inkMono)
                    MagpieTextAction(L10n.tr("打开", "Open", in: lang)) {
                        NSWorkspace.shared.open(repoURL)
                    }
                }
            }

            MagpieRowDivider()

            DingDingServiceSupportRow(lang: lang, onShowQR: onShowDingDingQR)
        }
    }
}

// MARK: - Live Cross-Tab Search ("查找设置" / "Search settings")

private struct SettingsSearchResultsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appLanguage) private var lang
    @ObservedObject var app: AirSnipAppController
    @ObservedObject var otaUpdater: OTAUpdateManager
    let query: String
    @Binding var recordingSlot: String?
    let onSelectTab: (SettingsTab) -> Void
    let onShowDingDingQR: () -> Void
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled

    private struct SearchEntry: Identifiable {
        let id: String
        let keywords: String
        let render: () -> AnyView
    }

    private func matches(_ keywords: String) -> Bool {
        keywords.lowercased().contains(query.lowercased())
    }

    private func syncLaunchAtLoginState() {
        let actual = LaunchAtLoginManager.isEnabled
        launchAtLogin = actual
        if app.config.autoStart != actual {
            app.updateConfig { $0.autoStart = actual }
        }
    }

    var body: some View {
        let p = MagpiePalette(colorScheme: colorScheme)
        let saveDirURL = OutputService.defaultSaveDirectoryURL(for: app.config)
        let genSub = SettingsTab.general.title(in: lang)
        let capSub = SettingsTab.captureAndPin.title(in: lang)
        let tbSub = SettingsTab.toolbar.title(in: lang)
        let hkSub = SettingsTab.hotkeys.title(in: lang)
        let edSub = SettingsTab.editor.title(in: lang)
        let ocrSub = SettingsTab.ocr.title(in: lang)
        let abSub = SettingsTab.about.title(in: lang)
        let audioSupported = app.config.recording.format.supportsAudio

        let generalEntries: [SearchEntry] = [
            SearchEntry(id: "gen.autostart", keywords: "通用 general 开机自动启动 登录启动 launch at login autostart") {
                AnyView(MagpieSettingRow(title: L10n.tr("开机自动启动", "Launch at Login", in: lang), subtitle: genSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { launchAtLogin },
                        set: { val in
                            if LaunchAtLoginManager.setEnabled(val) {
                                launchAtLogin = val
                                app.updateConfig { $0.autoStart = val }
                            } else {
                                ToastHUD.show(
                                    L10n.tr(
                                        "无法更改登录项，请在系统设置 → 通用 → 登录项中检查",
                                        "Unable to change Login Item. Please check System Settings → General → Login Items",
                                        in: lang
                                    ),
                                    symbol: "exclamationmark.triangle.fill",
                                    tint: .systemOrange,
                                    duration: 3.0
                                )
                            }
                        }
                    ))
                })
            },
            SearchEntry(id: "gen.lang", keywords: "通用 general 语言 英文 中文 language english chinese") {
                AnyView(MagpieSettingRow(title: L10n.tr("语言", "Language", in: lang), subtitle: genSub) {
                    MagpieSegmentedPicker(
                        options: AppLanguage.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.language },
                            set: { l in app.updateConfig { $0.language = l } }
                        )
                    )
                })
            },
            SearchEntry(id: "gen.theme", keywords: "通用 general 外观 主题 深色 浅色 跟随系统 appearance theme dark light") {
                AnyView(MagpieSettingRow(title: L10n.tr("外观", "Appearance", in: lang), subtitle: genSub) {
                    MagpieSegmentedPicker(
                        options: ThemeSetting.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.theme },
                            set: { t in app.updateConfig { $0.theme = t } }
                        )
                    )
                })
            },
            SearchEntry(id: "gen.scale", keywords: "通用 general 工具栏缩放 大小 比例 toolbar scale 100% 125% 150%") {
                AnyView(MagpieSettingRow(title: L10n.tr("工具栏缩放", "Toolbar Scale", in: lang), subtitle: genSub) {
                    MagpieSegmentedPicker(
                        options: UiScaleSetting.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.uiScale },
                            set: { s in app.updateConfig { $0.uiScale = s } }
                        )
                    )
                })
            },
            SearchEntry(id: "gen.esc", keywords: "通用 general 有标注时按两次 Esc 退出 取消 确认 cancel escape") {
                AnyView(MagpieSettingRow(title: L10n.tr("有标注时按两次 Esc 退出", "Press Esc Twice to Cancel", in: lang), subtitle: genSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.confirmCancel },
                        set: { v in app.updateConfig { $0.confirmCancel = v } }
                    ))
                })
            },
            SearchEntry(id: "gen.toast", keywords: "通用 general 操作完成提示 toast notification 已复制 已保存") {
                AnyView(MagpieSettingRow(title: L10n.tr("操作完成提示", "Completion Toast", in: lang), subtitle: genSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.showCompletionToast },
                        set: { v in app.updateConfig { $0.showCompletionToast = v } }
                    ))
                })
            },
            SearchEntry(id: "gen.perm.screen", keywords: "通用 general 权限 屏幕录制 录屏 授权 screen recording permission") {
                AnyView(MagpieSettingRow(title: L10n.tr("屏幕录制权限", "Screen Recording", in: lang), subtitle: genSub) {
                    MagpieTextAction(L10n.tr("前往查看", "Open General", in: lang)) { onSelectTab(.general) }
                })
            },
            SearchEntry(id: "gen.perm.ax", keywords: "通用 general 权限 辅助功能 授权 accessibility permission") {
                AnyView(MagpieSettingRow(title: L10n.tr("辅助功能权限", "Accessibility", in: lang), subtitle: genSub) {
                    MagpieTextAction(L10n.tr("前往查看", "Open General", in: lang)) { onSelectTab(.general) }
                })
            }
        ]

        let captureAndPinEntries: [SearchEntry] = [
            SearchEntry(id: "cap.compress", keywords: "截图 capture 智能无损压缩 pngquant oxipng png compression lossless") {
                AnyView(MagpieSettingRow(title: L10n.tr("智能无损压缩", "Smart Lossless Compression", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.smartPngCompression },
                        set: { v in app.updateConfig { $0.smartPngCompression = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.quality", keywords: "截图 capture 压缩档位 视觉无损 均衡 高压缩 compression level quality") {
                AnyView(MagpieSettingRow(title: L10n.tr("压缩档位", "Compression Level", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: PngCompressionQualityPreset.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.pngCompressionQuality },
                            set: { q in app.updateConfig { $0.pngCompressionQuality = q } }
                        )
                    )
                    .disabled(!app.config.smartPngCompression)
                })
            },
            SearchEntry(id: "cap.clipcompress", keywords: "截图 capture 压缩剪贴板图片 复制 clipboard compress") {
                AnyView(MagpieSettingRow(title: L10n.tr("压缩剪贴板图片", "Compress Clipboard Images", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.compressClipboardPng },
                        set: { v in app.updateConfig { $0.compressClipboardPng = v } }
                    ))
                    .disabled(!app.config.smartPngCompression)
                })
            },
            SearchEntry(id: "cap.savedir", keywords: "截图 capture 保存位置 目录 路径 下载 save location directory downloads") {
                AnyView(MagpieSettingRow(title: L10n.tr("保存位置", "Save Location", in: lang), subtitle: capSub) {
                    HStack(spacing: 6) {
                        Text(OutputService.displayPath(for: saveDirURL))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(p.inkMono)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 260, alignment: .trailing)
                        MagpieCopyButton(value: saveDirURL.path)
                        MagpieTextAction(L10n.tr("打开", "Open", in: lang)) {
                            try? FileManager.default.createDirectory(at: saveDirURL, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(saveDirURL)
                        }
                        MagpieTextAction(L10n.tr("更改…", "Change…", in: lang)) {
                            if let chosen = OutputService.chooseSaveDirectory(initial: saveDirURL) {
                                app.updateConfig { $0.lastSaveDirectory = chosen.path }
                            }
                        }
                    }
                })
            },
            SearchEntry(id: "cap.asksave", keywords: "截图 capture 每次询问保存位置 另存为 弹窗 ask where to save each time dialog") {
                AnyView(MagpieSettingRow(title: L10n.tr("每次询问保存位置", "Ask Where to Save Each Time", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.askBeforeSave },
                        set: { v in app.updateConfig { $0.askBeforeSave = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.format", keywords: "截图 capture 默认格式 PNG JPEG WebP 导出 default format") {
                AnyView(MagpieSettingRow(title: L10n.tr("默认格式", "Default Format", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: ExportImageFormat.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { app.config.lastSaveFormat },
                            set: { f in app.updateConfig { $0.lastSaveFormat = f } }
                        )
                    )
                })
            },
            SearchEntry(id: "cap.namestyle", keywords: "截图 capture 文件命名 命名格式 日期时间 时间戳 仅日期 filename format name style datetime timestamp date") {
                AnyView(MagpieSettingRow(title: L10n.tr("文件命名", "Filename Format", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: NameStyle.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.nameStyle },
                            set: { s in app.updateConfig { $0.nameStyle = s } }
                        )
                    )
                })
            },
            SearchEntry(id: "cap.winsnap", keywords: "截图 capture 窗口 窗体 自动识别窗口 吸附 snap to windows snap window") {
                AnyView(MagpieSettingRow(title: L10n.tr("自动识别窗口", "Snap to Windows", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.windowSnap },
                        set: { v in app.updateConfig { $0.windowSnap = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.longshot", keywords: "截图 capture 页面长截图 自动翻页 滚动长截图 scrolling longshot auto-scroll") {
                AnyView(MagpieSettingRow(title: L10n.tr("页面长截图自动翻页", "Auto-Scroll Longshot", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.longshotAutoScroll },
                        set: { v in app.updateConfig { $0.longshotAutoScroll = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.lsspeed", keywords: "截图 capture 长截图翻页速度 翻页速度 滚动速度 慢 标准 快 longshot scroll speed") {
                AnyView(MagpieSettingRow(title: L10n.tr("长截图翻页速度", "Longshot Scroll Speed", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: LongshotScrollSpeed.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.longshotScrollSpeed },
                            set: { s in app.updateConfig { $0.longshotScrollSpeed = s } }
                        )
                    )
                    .disabled(!app.config.longshotAutoScroll)
                })
            },
            SearchEntry(id: "cap.lsmax", keywords: "截图 capture 长截图高度上限 高度上限 最大高度 像素 max longshot height px") {
                AnyView(MagpieSettingRow(title: L10n.tr("长截图高度上限", "Max Longshot Height", in: lang), subtitle: capSub) {
                    MagpieStepperPill(
                        displayValue: "\(app.config.longshotMaxHeight) px",
                        canDecrement: app.config.longshotMaxHeight > 5000,
                        canIncrement: app.config.longshotMaxHeight < 60000,
                        onDecrement: {
                            app.updateConfig { $0.longshotMaxHeight = max(5000, $0.longshotMaxHeight - 5000) }
                        },
                        onIncrement: {
                            app.updateConfig { $0.longshotMaxHeight = min(60000, $0.longshotMaxHeight + 5000) }
                        }
                    )
                })
            },
            SearchEntry(id: "cap.pinpos", keywords: "截图 capture 贴图初始位置 初始位置 原位置 屏幕居中 initial pin position center original") {
                AnyView(MagpieSettingRow(title: L10n.tr("贴图初始位置", "Initial Pin Position", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: PinPosition.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.pinPosition },
                            set: { pos in app.updateConfig { $0.pinPosition = pos } }
                        )
                    )
                })
            },
            SearchEntry(id: "cap.pin", keywords: "截图 capture 贴图显示边框 贴图边框 show pin border") {
                AnyView(MagpieSettingRow(title: L10n.tr("贴图显示边框", "Show Pin Border", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.pinBorder },
                        set: { b in app.updateConfig { $0.pinBorder = b } }
                    ))
                })
            },
            SearchEntry(id: "cap.pinmax", keywords: "截图 capture 贴图数量上限 数量上限 最大贴图数 max active pins count") {
                AnyView(MagpieSettingRow(title: L10n.tr("贴图数量上限", "Max Active Pins", in: lang), subtitle: capSub) {
                    MagpieStepperPill(
                        displayValue: lang.isEnglish ? "\(app.config.pinMaxCount) pins" : "\(app.config.pinMaxCount) 张",
                        canDecrement: app.config.pinMaxCount > 5,
                        canIncrement: app.config.pinMaxCount < 50,
                        onDecrement: {
                            app.updateConfig { $0.pinMaxCount = max(5, $0.pinMaxCount - 5) }
                        },
                        onIncrement: {
                            app.updateConfig { $0.pinMaxCount = min(50, $0.pinMaxCount + 5) }
                        }
                    )
                })
            }
        ]

        let recordingEntries: [SearchEntry] = [
            SearchEntry(id: "cap.record.fmt", keywords: "屏幕录像 录屏 视频 录屏默认格式 MP4 MOV HEVC GIF 透明圆角 screen recording format video alpha") {
                AnyView(MagpieSettingRow(title: L10n.tr("录屏默认格式", "Recording Format", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: RecordingFormat.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { app.config.recording.format },
                            set: { fmt in app.updateConfig { $0.recording.format = fmt } }
                        )
                    )
                })
            },
            SearchEntry(id: "cap.record.fps", keywords: "屏幕录像 录屏 录屏帧率 帧率 30 60 FPS frame rate") {
                AnyView(MagpieSettingRow(title: L10n.tr("录屏帧率", "Frame Rate", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: RecordingFrameRate.allCases.map { ($0, $0.title) },
                        selection: Binding(
                            get: { app.config.recording.frameRate },
                            set: { fps in app.updateConfig { $0.recording.frameRate = fps } }
                        )
                    )
                    .disabled(!audioSupported)
                })
            },
            SearchEntry(id: "cap.record.quality", keywords: "屏幕录像 录屏 录屏画质 画质 视频质量 标准 高画质 video quality standard high") {
                AnyView(MagpieSettingRow(title: L10n.tr("录屏画质", "Video Quality", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: RecordingQuality.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.recording.quality },
                            set: { q in app.updateConfig { $0.recording.quality = q } }
                        )
                    )
                    .disabled(!audioSupported)
                })
            },
            SearchEntry(id: "cap.record.sysaudio", keywords: "屏幕录像 录屏 录制系统声音 系统音频 桌面声音 内录 record system audio") {
                AnyView(MagpieSettingRow(title: L10n.tr("录制系统声音", "Record System Audio", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.recording.captureSystemAudio },
                        set: { v in app.updateConfig { $0.recording.captureSystemAudio = v } }
                    ))
                    .disabled(!audioSupported)
                })
            },
            SearchEntry(id: "cap.record.mic", keywords: "屏幕录像 录屏 录制麦克风 麦克风 话筒 语音 音频 record microphone mic") {
                AnyView(MagpieSettingRow(title: L10n.tr("录制麦克风", "Record Microphone", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.recording.captureMicrophone },
                        set: { v in app.updateConfig { $0.recording.captureMicrophone = v } }
                    ))
                    .disabled(!audioSupported)
                })
            },
            SearchEntry(id: "cap.record.cursor", keywords: "屏幕录像 录屏 录屏显示鼠标光标 鼠标 光标 指针 show mouse cursor") {
                AnyView(MagpieSettingRow(title: L10n.tr("录屏显示鼠标光标", "Show Mouse Cursor", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.recording.showCursor },
                        set: { v in app.updateConfig { $0.recording.showCursor = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.record.clicks", keywords: "屏幕录像 录屏 高亮鼠标点击 点击高亮 点击波纹 highlight mouse clicks ripple") {
                AnyView(MagpieSettingRow(title: L10n.tr("高亮鼠标点击", "Highlight Mouse Clicks", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.recording.highlightClicks },
                        set: { v in app.updateConfig { $0.recording.highlightClicks = v } }
                    ))
                })
            },
            SearchEntry(id: "cap.record.countdown", keywords: "屏幕录像 录屏 开录前倒计时 倒计时 3秒 start countdown 3s") {
                AnyView(MagpieSettingRow(title: L10n.tr("开录前倒计时", "Start Countdown", in: lang), subtitle: capSub) {
                    MagpieSegmentedPicker(
                        options: RecordingCountdown.allCases.map { ($0, $0.title(in: lang)) },
                        selection: Binding(
                            get: { app.config.recording.countdown },
                            set: { c in app.updateConfig { $0.recording.countdown = c } }
                        )
                    )
                })
            },
            SearchEntry(id: "cap.record.clipboard", keywords: "屏幕录像 录屏 录屏完成后复制文件到剪贴板 复制视频 剪贴板 copy recording to clipboard") {
                AnyView(MagpieSettingRow(title: L10n.tr("录屏完成后复制文件到剪贴板", "Copy Recording to Clipboard", in: lang), subtitle: capSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.recording.copyFileToClipboard },
                        set: { v in app.updateConfig { $0.recording.copyFileToClipboard = v } }
                    ))
                })
            }
        ]

        let toolbarAndHotkeyEntries: [SearchEntry] = [
            SearchEntry(id: "tb.slots", keywords: "工具栏 toolbar 槽位 隐藏 显示 按钮 矩形 箭头 模糊 聚光灯 items") {
                AnyView(MagpieSettingRow(title: L10n.tr("悬浮工具栏槽位", "Floating Toolbar Items", in: lang), subtitle: tbSub) {
                    MagpieTextAction(L10n.tr("打开工具栏设置", "Open Toolbar", in: lang), prominent: true) { onSelectTab(.toolbar) }
                })
            },
            SearchEntry(id: "hk.shot", keywords: "快捷键 shortcuts 热键 开始截图 ^A ⌃A screenshot capture area hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("开始截图", "Capture Area", in: lang), subtitle: hkSub, slotID: "s.global.screenshot", binding: app.config.hotkeys.screenshot, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.screenshot = b }
                })
            },
            SearchEntry(id: "hk.win", keywords: "快捷键 shortcuts 热键 独立窗体截图 窗体截图 窗口截图 ^S ⌃S capture window hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("独立窗体截图", "Capture Window", in: lang), subtitle: hkSub, slotID: "s.global.window", binding: app.config.hotkeys.windowCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.windowCapture = b }
                })
            },
            SearchEntry(id: "hk.ls", keywords: "快捷键 shortcuts 热键 页面长截图 滚动截图 ^D ⌃D scrolling capture longshot hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("页面长截图", "Scrolling Capture", in: lang), subtitle: hkSub, slotID: "s.global.ls", binding: app.config.hotkeys.longshotCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.longshotCapture = b }
                })
            },
            SearchEntry(id: "hk.rec", keywords: "快捷键 shortcuts 热键 屏幕录像 录屏 ^V ⌃V V record screen video hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("屏幕录像", "Record Screen", in: lang), subtitle: hkSub, slotID: "s.global.rec", binding: app.config.hotkeys.recordCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.recordCapture = b }
                })
            },
            SearchEntry(id: "hk.winrec", keywords: "快捷键 shortcuts 热键 独立窗体录像 窗体录像 窗口录像 record window video hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("独立窗体录像", "Record Window", in: lang), subtitle: hkSub, slotID: "s.global.winrec", binding: app.config.hotkeys.windowRecordCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.windowRecordCapture = b }
                })
            },
            SearchEntry(id: "hk.ocr", keywords: "快捷键 shortcuts 热键 截图识字 ^F ⌃F capture ocr hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("截图识字", "Capture & OCR", in: lang), subtitle: hkSub, slotID: "s.global.ocr", binding: app.config.hotkeys.ocrCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.ocrCapture = b }
                })
            },
            SearchEntry(id: "hk.trans.sel", keywords: "快捷键 shortcuts 热键 划词翻译 选中翻译 translate selection Option D ⌥D") {
                AnyView(HotkeyRow(title: L10n.tr("划词翻译", "Translate Selection", in: lang), subtitle: hkSub, slotID: "s.global.trans.sel", binding: app.config.hotkeys.translateSelection, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.translateSelection = b }
                })
            },
            SearchEntry(id: "hk.trans.cap", keywords: "快捷键 shortcuts 热键 截图翻译 Capture & Translate Option S ⌥S translate capture") {
                AnyView(HotkeyRow(title: L10n.tr("截图翻译", "Capture & Translate", in: lang), subtitle: hkSub, slotID: "s.global.trans.cap", binding: app.config.hotkeys.translateCapture, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.translateCapture = b }
                })
            },
            SearchEntry(id: "hk.pin", keywords: "快捷键 shortcuts 热键 剪贴板贴图 贴图 Pin from Clipboard F3 pin hotkey") {
                AnyView(HotkeyRow(title: L10n.tr("剪贴板贴图", "Pin from Clipboard", in: lang), subtitle: hkSub, slotID: "s.global.pin", binding: app.config.hotkeys.pin, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.pin = b }
                })
            },
            SearchEntry(id: "hk.pinborder", keywords: "快捷键 shortcuts 热键 切换贴图边框 贴图边框 Toggle Pin Borders ^F3 ⌃F3") {
                AnyView(HotkeyRow(title: L10n.tr("切换贴图边框", "Toggle Pin Borders", in: lang), subtitle: hkSub, slotID: "s.global.pinborder", binding: app.config.hotkeys.pinBorderToggle, recordingSlot: $recordingSlot, hotkeyManager: app.hotkeyManager) { b in
                    app.updateConfig { $0.hotkeys.pinBorderToggle = b }
                })
            }
        ]

        let editorOcrAndAboutEntries: [SearchEntry] = [
            SearchEntry(id: "ed.style", keywords: "标注 annotation 线宽 模糊强度 字号 实心填充 调色板 颜色 stroke blur font solid fill color") {
                AnyView(MagpieSettingRow(title: L10n.tr("标注默认样式与颜色", "Annotation Style & Colors", in: lang), subtitle: edSub) {
                    MagpieTextAction(L10n.tr("打开标注设置", "Open Annotation", in: lang), prominent: true) { onSelectTab(.editor) }
                })
            },
            SearchEntry(id: "ocr.lang", keywords: "OCR 与翻译 默认识别语言 识别语种 识别语言 中文 英文 日语 韩语 recognition language vision") {
                AnyView(MagpieSettingRow(title: L10n.tr("默认识别语言", "Recognition Language", in: lang), subtitle: ocrSub) {
                    MagpieMenuPicker(
                        L10n.tr("默认识别语言", "Recognition Language", in: lang),
                        options: OcrConfig.supportedOptions(in: lang).map { ($0.tag, $0.label) },
                        selection: Binding(
                            get: { app.config.ocr.language },
                            set: { newLang in
                                app.updateConfig { $0.ocr.language = newLang }
                                OCRWorkerClient.shared.scheduleBackgroundPrewarm(languagePreference: newLang)
                            }
                        ),
                        minWidth: 132
                    )
                })
            },
            SearchEntry(id: "ocr.autocopy", keywords: "OCR 与翻译 自动复制识别结果 自动复制 识字复制 auto-copy result") {
                AnyView(MagpieSettingRow(title: L10n.tr("自动复制识别结果", "Auto-Copy Result", in: lang), subtitle: ocrSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.ocr.autoCopy },
                        set: { ac in app.updateConfig { $0.ocr.autoCopy = ac } }
                    ))
                })
            },
            SearchEntry(id: "ocr.merge", keywords: "OCR 与翻译 合并段落换行 合并换行 段落 merge line breaks") {
                AnyView(MagpieSettingRow(title: L10n.tr("合并段落换行", "Merge Line Breaks", in: lang), subtitle: ocrSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.ocr.mergeLineBreaks },
                        set: { mb in app.updateConfig { $0.ocr.mergeLineBreaks = mb } }
                    ))
                })
            },
            SearchEntry(id: "ocr.qr", keywords: "OCR 与翻译 识别二维码与条码 二维码 条码 扫码 detect qr barcodes") {
                AnyView(MagpieSettingRow(title: L10n.tr("识别二维码与条码", "Detect QR & Barcodes", in: lang), subtitle: ocrSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.ocr.detectBarcodes },
                        set: { db in app.updateConfig { $0.ocr.detectBarcodes = db } }
                    ))
                })
            },
            SearchEntry(id: "ocr.targetlang", keywords: "OCR 与翻译 翻译目标语言 目标语言 翻译语种 target language translation") {
                AnyView(MagpieSettingRow(title: L10n.tr("翻译目标语言", "Target Language", in: lang), subtitle: ocrSub) {
                    MagpieMenuPicker(
                        L10n.tr("目标语言", "Target Language", in: lang),
                        options: TranslationConfig.languageOptions.map { ($0.tag, $0.label) },
                        selection: Binding(
                            get: { app.config.translation.targetLanguage },
                            set: { language in app.updateConfig { $0.translation.targetLanguage = language } }
                        ),
                        minWidth: 132
                    )
                })
            },
            SearchEntry(id: "ocr.selbtn", keywords: "OCR 与翻译 划词后显示翻译按钮 悬浮翻译按钮 取词 show floating translate button") {
                AnyView(MagpieSettingRow(title: L10n.tr("划词后显示翻译按钮", "Show Floating Translate Button", in: lang), subtitle: ocrSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.translation.showSelectionButton },
                        set: { enabled in app.updateConfig { $0.translation.showSelectionButton = enabled } }
                    ))
                })
            },
            SearchEntry(id: "ab.ver", keywords: "关于 about 版本 更新 检查更新 version check for updates") {
                let rel = otaUpdater.phase.associatedRelease ?? otaUpdater.availableRelease
                return AnyView(MagpieSettingRow(title: L10n.tr("版本", "Version", in: lang), subtitle: abSub) {
                    HStack(spacing: 12) {
                        Text(UpdateChecker.currentVersion)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(p.inkMono)
                        if case .checking = otaUpdater.phase {
                            MagpieTextAction(L10n.tr("检查中…", "Checking…", in: lang)) {}
                                .disabled(true)
                        } else if let rel, !otaUpdater.phase.isBusy {
                            MagpieTextAction(L10n.tr("更新至 v\(rel.version)", "Update to v\(rel.version)", in: lang), prominent: true) {
                                otaUpdater.presentAvailableUpdate()
                            }
                        } else {
                            MagpieTextAction(L10n.tr("检查更新", "Check for Updates", in: lang)) {
                                otaUpdater.checkManually()
                            }
                        }
                    }
                })
            },
            SearchEntry(id: "ab.autoupdate", keywords: "关于 about 自动更新检查 自动检查更新 OTA 升级 automatic update check") {
                AnyView(MagpieSettingRow(title: L10n.tr("自动更新检查", "Automatic Update Check", in: lang), subtitle: abSub) {
                    MagpieBooleanSwitch(isOn: Binding(
                        get: { app.config.autoCheckUpdate },
                        set: { v in app.updateConfig { $0.autoCheckUpdate = v } }
                    ))
                })
            },
            SearchEntry(id: "ab.dingding", keywords: "关于 about 服务支持 叮叮提醒 微信小程序 提供服务 二维码 小程序码 dingding wechat mini program service provider qrcode yinso") {
                AnyView(DingDingServiceSupportRow(lang: lang, onShowQR: onShowDingDingQR))
            }
        ]

        let allEntries = generalEntries
            + captureAndPinEntries
            + recordingEntries
            + toolbarAndHotkeyEntries
            + editorOcrAndAboutEntries
        let matched = allEntries.filter { matches($0.keywords) }

        MagpieCard {
            if matched.isEmpty {
                VStack(spacing: 6) {
                    Text(L10n.tr("未找到与「\(query)」匹配的设置项", "No settings matching \"\(query)\"", in: lang))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(p.inkPrimary)
                    Text(L10n.tr(
                        "请尝试输入关键词，如：压缩、窗口、长截图、翻译、快捷键",
                        "Try keywords like: compression, window, longshot, translate, shortcuts",
                        in: lang
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(p.inkSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 42)
            } else {
                ForEach(Array(matched.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        MagpieRowDivider()
                    }
                    item.render()
                }
            }
        }
        .onAppear {
            syncLaunchAtLoginState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            syncLaunchAtLoginState()
        }
    }
}
