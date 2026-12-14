import AppKit
import ApplicationServices
import Carbon
import SwiftUI
import AirSnipCore

enum SelectedTextService {
    static let maxSelectionLength = 8_192

    /// Password managers and credential vaults that must never be scraped by selection translation.
    static let sensitiveBundleIdentifiers: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop",
        "com.strongboxsafe.strongbox.macos",
        "com.apple.SecurityAgent"
    ]

    enum SelectionError: LocalizedError {
        case permissionRequired
        case noSelection

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return L10n.tr(
                    "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 iSnip 读取选中文字。",
                    "Please allow iSnip to read selected text in System Settings → Privacy & Security → Accessibility."
                )
            case .noSelection:
                return L10n.tr(
                    "未读取到选中文字；请先选中文字，或使用「截图翻译」。",
                    "No selected text found; select text first or use Capture & Translate."
                )
            }
        }
    }

    @discardableResult
    static func requestAccess() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func isSensitiveApplication(bundleIdentifier: String?) -> Bool {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        if sensitiveBundleIdentifiers.contains(raw) { return true }
        let lower = raw.lowercased()
        return lower.contains("1password") || lower.contains("bitwarden") || lower.contains("keepass")
    }

    static func readSelection(processID: pid_t, bundleIdentifier: String? = nil) throws -> String {
        guard AXIsProcessTrusted() else { throw SelectionError.permissionRequired }
        guard processID != ProcessInfo.processInfo.processIdentifier else { throw SelectionError.noSelection }
        guard !IsSecureEventInputEnabled(), !isSensitiveApplication(bundleIdentifier: bundleIdentifier) else {
            throw SelectionError.noSelection
        }

        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let focused = attribute(kAXFocusedUIElementAttribute, of: app),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            throw SelectionError.noSelection
        }

        // Walk the ancestor chain FIRST so nested children inside a secure password field
        // cannot be read before their AXSecureTextField ancestor is detected.
        var chain: [AXUIElement] = []
        var cursor = unsafeBitCast(focused, to: AXUIElement.self)
        for _ in 0..<8 {
            AXUIElementSetMessagingTimeout(cursor, 0.2)
            let role = attribute(kAXRoleAttribute, of: cursor) as? String
            let subrole = attribute(kAXSubroleAttribute, of: cursor) as? String
            if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole {
                throw SelectionError.noSelection
            }
            chain.append(cursor)
            guard let parent = attribute(kAXParentAttribute, of: cursor),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            cursor = unsafeBitCast(parent, to: AXUIElement.self)
        }

        for element in chain {
            if let selected = attribute(kAXSelectedTextAttribute, of: element) as? String {
                let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return String(trimmed.prefix(maxSelectionLength))
                }
            }
            if let range = attribute(kAXSelectedTextRangeAttribute, of: element),
               CFGetTypeID(range) == AXValueGetTypeID() {
                let value = unsafeBitCast(range, to: AXValue.self)
                var selectedRange = CFRange()
                if AXValueGetType(value) == .cfRange,
                   AXValueGetValue(value, .cfRange, &selectedRange),
                   selectedRange.location >= 0, selectedRange.length > 0 {
                    var result: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, value, &result) == .success,
                       let text = result as? String {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return String(trimmed.prefix(maxSelectionLength))
                        }
                    }
                }
            }
        }
        throw SelectionError.noSelection
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}

@MainActor
public final class SelectionTranslationController {
    public var onTranslate: ((String, NSPoint) -> Void)?
    public var canShowButton: (() -> Bool)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var selectionTask: Task<Void, Never>?
    private var mouseDownPoint: NSPoint?
    private var panel: NSPanel?
    private var selectedText = ""
    private var selectedProcessID: pid_t?
    private var currentTheme: ThemeSetting = .follow
    private var hasExplicitTheme = false

    public init() {}

    deinit {
        selectionTask?.cancel()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        let nc = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            nc.removeObserver(observer)
        }
    }

    public func setEnabled(_ enabled: Bool) {
        selectionTask?.cancel()
        selectionTask = nil
        mouseDownPoint = nil
        clearTransientSelection(releasePanel: !enabled)
        removeMonitorsAndObservers()
        guard enabled else { return }

        let globalMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .otherMouseDown,
            .keyDown,
            .scrollWheel
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: globalMask) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouse(event) }
        }

        let localMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .keyDown
        ]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: localMask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let pillPanel = self.panel, event.window === pillPanel, event.type != .keyDown {
                    return
                }
                self.selectionTask?.cancel()
                self.mouseDownPoint = nil
                self.clearTransientSelection()
            }
            return event
        }

        let nc = NSWorkspace.shared.notificationCenter
        let activateObs = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.selectionTask?.cancel()
                self.clearTransientSelection()
            }
        }
        let spaceObs = nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.selectionTask?.cancel()
                self.mouseDownPoint = nil
                self.clearTransientSelection()
            }
        }
        workspaceObservers = [activateObs, spaceObs]
    }

    private func removeMonitorsAndObservers() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if !workspaceObservers.isEmpty {
            let nc = NSWorkspace.shared.notificationCenter
            for observer in workspaceObservers {
                nc.removeObserver(observer)
            }
            workspaceObservers.removeAll()
        }
    }

    private func clearTransientSelection(releasePanel: Bool = false) {
        selectedText = ""
        selectedProcessID = nil
        panel?.orderOut(nil)
        if releasePanel {
            panel?.contentView = nil
            panel = nil
        }
    }

    private func handleMouse(_ event: NSEvent) {
        if event.type != .leftMouseDown && event.type != .leftMouseUp {
            selectionTask?.cancel()
            clearTransientSelection()
            mouseDownPoint = nil
            return
        }
        if event.type == .leftMouseDown {
            selectionTask?.cancel()
            clearTransientSelection()
            mouseDownPoint = NSEvent.mouseLocation
            return
        }
        guard let start = mouseDownPoint else { return }
        mouseDownPoint = nil
        let end = NSEvent.mouseLocation
        guard hypot(end.x - start.x, end.y - start.y) >= 4 || event.clickCount >= 2,
              AXIsProcessTrusted(), canShowButton?() != false,
              let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        guard !SelectedTextService.isSensitiveApplication(bundleIdentifier: bundleID) else { return }

        selectionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.canShowButton?() != false,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            // Perform synchronous Accessibility IPC off the main thread so slow target apps never stall iSnip UI.
            let text: String? = await Task.detached(priority: .userInitiated) {
                try? SelectedTextService.readSelection(processID: pid, bundleIdentifier: bundleID)
            }.value
            guard !Task.isCancelled, let text, !text.isEmpty,
                  self.canShowButton?() != false,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            self.selectedText = text
            self.selectedProcessID = pid
            self.showButton(near: end)
        }
    }

    public func refreshLanguage() {
        clearTransientSelection(releasePanel: true)
    }

    public func refreshTheme(_ theme: ThemeSetting) {
        currentTheme = theme
        hasExplicitTheme = true
        if let panel {
            applyTheme(theme, to: panel)
        }
    }

    private func applyTheme(_ theme: ThemeSetting, to window: NSWindow) {
        let resolvedAppearance: NSAppearance?
        switch theme {
        case .follow:
            resolvedAppearance = hasExplicitTheme ? nil : ToastHUD.preferredAppearance
        case .light:
            resolvedAppearance = NSAppearance(named: .aqua)
        case .dark:
            resolvedAppearance = NSAppearance(named: .darkAqua)
        }
        window.appearance = resolvedAppearance
        window.contentView?.appearance = resolvedAppearance
    }

    private func showButton(near point: NSPoint) {
        let isEn = L10n.current.isEnglish
        let size = NSSize(width: isEn ? 88 : 74, height: 30)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        guard let bounds = screen?.visibleFrame else { return }
        let frame = NSRect(
            x: max(bounds.minX + 6, min(point.x + 10, bounds.maxX - size.width - 6)),
            y: max(bounds.minY + 6, min(point.y - size.height - 8, bounds.maxY - size.height - 6)),
            width: size.width, height: size.height
        )
        if panel == nil {
            let bubble = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            bubble.hidesOnDeactivate = false
            bubble.level = .floating
            bubble.isOpaque = false
            bubble.backgroundColor = .clear
            bubble.hasShadow = true
            bubble.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let root = SelectionTranslatePillView { [weak self] in
                self?.translateSelection()
            }
            bubble.contentView = NSHostingView(rootView: root)
            panel = bubble
        }
        if let panel {
            applyTheme(currentTheme, to: panel)
        }
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }

    private func translateSelection() {
        let text = selectedText
        let anchor = panel.map { NSPoint(x: $0.frame.minX, y: $0.frame.minY) } ?? NSEvent.mouseLocation
        clearTransientSelection()
        guard !text.isEmpty else { return }
        onTranslate?(text, anchor)
    }
}

private struct SelectionTranslatePillView: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void

    var body: some View {
        let isDark = colorScheme == .dark
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "character.bubble")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(L10n.tr("翻译", "Translate"))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(isDark ? Color(red: 0.96, green: 0.96, blue: 0.97) : Color(red: 0.09, green: 0.09, blue: 0.11))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(isDark ? Color(red: 0.13, green: 0.13, blue: 0.15) : Color.white)
                    .overlay(
                        Capsule()
                            .strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .padding(1)
    }
}
