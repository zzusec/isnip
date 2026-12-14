import AppKit
import Foundation
import AirSnipCore

/// App-aware clipboard projection controller for copied screenshots.
/// Keeps zero idle overhead: registers a workspace activation observer only while the system
/// pasteboard still holds iSnip's latest screenshot, and releases all buffers immediately once
/// any other copy changes `NSPasteboard.general.changeCount`.
@MainActor
public final class SmartClipboardController {
    public static let shared = SmartClipboardController()

    private var generation: UInt64 = 0
    private var ownedPNGData: Data?
    private var ownedChangeCount: Int = -1
    private var activeMode: ClipboardTargetMode = .imageOnly
    private var materializedFileURL: URL?
    private var activationObserver: NSObjectProtocol?
    private var lastExternalBundleID: String?

    private static var ownBundleIdentifier: String? {
        Bundle.main.bundleIdentifier
    }

    private static func isOwnBundleIdentifier(_ bundleID: String?) -> Bool {
        guard let own = ownBundleIdentifier, !own.isEmpty, let candidate = bundleID else {
            return false
        }
        return candidate == own
    }

    private init() {
        let initialFrontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if !Self.isOwnBundleIdentifier(initialFrontID) {
            lastExternalBundleID = initialFrontID
        }
    }

    private func resolvedExternalBundleIdentifier() -> String? {
        let currentFrontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if Self.isOwnBundleIdentifier(currentFrontID) {
            return lastExternalBundleID
        }
        lastExternalBundleID = currentFrontID
        return currentFrontID
    }

    @discardableResult
    public func publishScreenshot(pngData: Data) -> UInt64 {
        generation &+= 1
        ownedPNGData = pngData
        materializedFileURL = nil

        let targetMode = TerminalClipboardPolicy.mode(
            forBundleIdentifier: resolvedExternalBundleIdentifier()
        )
        writeProjection(data: pngData, mode: targetMode)
        installActivationObserverIfNeeded()
        return generation
    }

    public func isOwned(generation expectedGeneration: UInt64) -> Bool {
        guard expectedGeneration == generation, ownedPNGData != nil else { return false }
        guard NSPasteboard.general.changeCount == ownedChangeCount else {
            clearOwnership()
            return false
        }
        return true
    }

    @discardableResult
    public func upgradeCompressedData(_ pngData: Data, generation expectedGeneration: UInt64) -> Bool {
        guard isOwned(generation: expectedGeneration) else { return false }
        ownedPNGData = pngData
        if let existingFile = materializedFileURL {
            _ = try? TerminalClipboardTempStore.writeTemporaryPNG(pngData, toExistingURL: existingFile)
        }
        let targetMode = TerminalClipboardPolicy.mode(
            forBundleIdentifier: resolvedExternalBundleIdentifier()
        )
        writeProjection(data: pngData, mode: targetMode)
        return true
    }

    public func clearOwnership() {
        let hadData = ownedPNGData != nil
        ownedPNGData = nil
        ownedChangeCount = -1
        activeMode = .imageOnly
        materializedFileURL = nil
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activationObserver = nil
        }
        if hadData {
            MemoryReclaimer.schedule()
        }
    }

    private func installActivationObserverIfNeeded() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleFrontmostAppChanged(bundleIdentifier: bundleID)
            }
        }
    }

    private func handleFrontmostAppChanged(bundleIdentifier: String?) {
        guard let pngData = ownedPNGData else {
            clearOwnership()
            return
        }
        guard NSPasteboard.general.changeCount == ownedChangeCount else {
            clearOwnership()
            return
        }
        guard !Self.isOwnBundleIdentifier(bundleIdentifier) else {
            return
        }
        lastExternalBundleID = bundleIdentifier
        let targetMode = TerminalClipboardPolicy.mode(forBundleIdentifier: bundleIdentifier)
        guard targetMode != activeMode else { return }
        writeProjection(data: pngData, mode: targetMode)
    }

    private func writeProjection(data: Data, mode: ClipboardTargetMode) {
        let pb = NSPasteboard.general
        pb.clearContents()

        let item = NSPasteboardItem()
        item.setData(data, forType: .png)

        switch mode {
        case .imageOnly:
            break
        case .finderFile:
            if let fileURL = ensureTempFileURL(for: data) {
                item.setString(fileURL.absoluteString, forType: .fileURL)
            }
        case .terminalPath:
            if let fileURL = ensureTempFileURL(for: data) {
                item.setString(fileURL.absoluteString, forType: .fileURL)
                item.setString(TerminalClipboardPolicy.formattedTerminalPath(for: fileURL), forType: .string)
            }
        }

        pb.writeObjects([item])
        ownedChangeCount = pb.changeCount
        activeMode = mode
    }

    private func ensureTempFileURL(for data: Data) -> URL? {
        if let existing = materializedFileURL, FileManager.default.fileExists(atPath: existing.path) {
            return existing
        }
        guard let created = try? TerminalClipboardTempStore.writeTemporaryPNG(data) else {
            return nil
        }
        materializedFileURL = created
        return created
    }
}
