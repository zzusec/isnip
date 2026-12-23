import AppKit
import Foundation
import SwiftUI
import AirSnipCore

public enum OTAUpdatePhase: Equatable {
    case idle
    case checking
    case ready(UpdateReleaseInfo)
    case downloading(release: UpdateReleaseInfo, progress: Double, writtenBytes: Int64, totalBytes: Int64)
    case verifying(release: UpdateReleaseInfo)
    case installing(release: UpdateReleaseInfo)
    case failed(release: UpdateReleaseInfo?, message: String)

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    public var isInstalling: Bool {
        if case .installing = self {
            return true
        }
        return false
    }

    public var associatedRelease: UpdateReleaseInfo? {
        switch self {
        case .ready(let rel),
             .downloading(let rel, _, _, _),
             .verifying(let rel),
             .installing(let rel):
            return rel
        case .failed(let rel, _):
            return rel
        case .idle, .checking:
            return nil
        }
    }
}

/// Validates every HTTP redirect against the strict HTTPS GitHub allowlist.
private final class OTATrustedRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, ReleaseAssetSelector.isTrustedHTTPSDownloadURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Streams a remote file to disk with redirect validation, live progress reporting, and race-free cancellation.
private final class OTADownloadClient: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var isCancelled = false

    init(destinationURL: URL, onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws -> URL {
        guard ReleaseAssetSelector.isTrustedHTTPSDownloadURL(url) else {
            throw NSError(domain: "iSnip.OTA", code: 19, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("拒绝不受信任的更新下载地址。", "Rejected untrusted update download URL.")
            ])
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let shouldStart = lock.withLock { () -> Bool in
                    if isCancelled { return false }
                    self.continuation = cont
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.timeoutIntervalForRequest = 20
                    cfg.timeoutIntervalForResource = 300
                    let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
                    var req = URLRequest(url: url)
                    req.setValue("iSnip/\(UpdateChecker.currentVersion)", forHTTPHeaderField: "User-Agent")
                    let t = s.downloadTask(with: req)
                    self.session = s
                    self.task = t
                    return true
                }
                if !shouldStart {
                    cont.resume(throwing: CancellationError())
                    return
                }
                let t = lock.withLock { self.task }
                t?.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        let (t, s, cont) = lock.withLock { () -> (URLSessionDownloadTask?, URLSession?, CheckedContinuation<URL, Error>?) in
            isCancelled = true
            let task = self.task
            let sess = self.session
            let c = self.continuation
            self.task = nil
            self.session = nil
            self.continuation = nil
            return (task, sess, c)
        }
        t?.cancel()
        s?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<URL, Error>) {
        let (cont, s) = lock.withLock { () -> (CheckedContinuation<URL, Error>?, URLSession?) in
            let c = continuation
            let sess = session
            continuation = nil
            task = nil
            session = nil
            return (c, sess)
        }
        s?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, ReleaseAssetSelector.isTrustedHTTPSDownloadURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        } else {
            fraction = 0
        }
        onProgress(fraction, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(NSError(domain: "iSnip.OTA", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("下载更新包失败（HTTP \(http.statusCode)）", "Download failed (HTTP \(http.statusCode))")
            ])))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            _ = chmod(destinationURL.path, 0o600)
            finish(with: .success(destinationURL))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as? URLError)?.code == .cancelled {
            finish(with: .failure(CancellationError()))
        } else {
            finish(with: .failure(error))
        }
    }
}

/// Manages periodic background update checks, automatic reminder prompts, and verified in-app OTA installation.
@MainActor
public final class OTAUpdateManager: ObservableObject {
    public enum LastCheckOutcome: Equatable {
        case none
        case upToDate
        case failed(String)
    }

    @Published public private(set) var phase: OTAUpdatePhase = .idle
    @Published public private(set) var availableRelease: UpdateReleaseInfo?
    @Published public private(set) var lastCheckOutcome: LastCheckOutcome = .none
    @Published public var appLanguage: AppLanguage = .system

    private weak var appController: AirSnipAppController?
    private var periodicTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var lastCheckDate: Date = .distantPast
    private var isCheckingInFlight = false
    private var promotedToManualCheck = false
    private var installGeneration: UInt64 = 0
    private var autoPromptedVersions: Set<String> = []
    private var activeTask: Task<Void, Never>?
    private var activeDownloadClient: OTADownloadClient?
    private var activeSwapProcess: Process?
    private var activeStageRootURL: URL?
    private var updateWindow: NSWindow?
    private var windowCloseObserver: NSObjectProtocol?
    public var confirmReadyToInstallHandler: (@MainActor () -> Bool)?

    private static let initialCheckDelaySeconds: UInt64 = 3
    private static let periodicCheckIntervalSeconds: TimeInterval = 12 * 60 * 60
    private static let wakeMinimumIntervalSeconds: TimeInterval = 6 * 60 * 60

    public init() {}

    public func startAutomaticChecks(appController: AirSnipAppController) {
        self.appController = appController
        self.appLanguage = appController.config.language
        syncAutoCheckSchedule()

        guard appController.config.autoCheckUpdate else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.initialCheckDelaySeconds * 1_000_000_000)
            guard let self, self.appController?.config.autoCheckUpdate == true else { return }
            await self.performCheck(userInitiated: false, allowAutomaticPrompt: false)
        }
    }

    public func syncAutoCheckSchedule() {
        periodicTimer?.invalidate()
        periodicTimer = nil
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }

        guard let appController else { return }
        appLanguage = appController.config.language
        guard appController.config.autoCheckUpdate else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: Self.periodicCheckIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.appController?.config.autoCheckUpdate == true else { return }
                await self.performCheck(userInitiated: false)
            }
        }
        timer.tolerance = 300
        periodicTimer = timer

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.appController?.config.autoCheckUpdate == true else { return }
                if Date().timeIntervalSince(self.lastCheckDate) >= Self.wakeMinimumIntervalSeconds {
                    await self.performCheck(userInitiated: false)
                }
            }
        }
    }

    public func refreshTheme(_ theme: ThemeSetting) {
        guard let win = updateWindow else { return }
        applyTheme(theme, to: win)
    }

    public func checkManually() {
        if case .checking = phase {
            return
        }
        if isCheckingInFlight {
            promotedToManualCheck = true
            if !phase.isBusy {
                phase = .checking
            }
            return
        }
        guard !phase.isBusy else {
            presentUpdateWindow()
            return
        }
        Task { @MainActor [weak self] in
            await self?.performCheck(userInitiated: true)
        }
    }

    public func presentAvailableUpdate() {
        if let rel = availableRelease {
            switch phase {
            case .idle, .failed:
                phase = .ready(rel)
            default:
                break
            }
            presentUpdateWindow()
        } else {
            checkManually()
        }
    }

    public func performCheck(userInitiated: Bool, allowAutomaticPrompt: Bool = true) async {
        guard !phase.isBusy, !isCheckingInFlight else { return }
        isCheckingInFlight = true
        promotedToManualCheck = false
        defer {
            isCheckingInFlight = false
            promotedToManualCheck = false
        }

        let initialLang = appController?.config.language ?? appLanguage
        appLanguage = initialLang
        lastCheckDate = Date()

        let previousRelease = availableRelease
        if userInitiated {
            phase = .checking
        }

        let result = await UpdateChecker.checkLatest()
        let effectiveUserInitiated = userInitiated || promotedToManualCheck
        let lang = appController?.config.language ?? appLanguage
        appLanguage = lang

        // Never clobber an active download/verification/install started while a check was in flight.
        switch phase {
        case .downloading, .verifying, .installing:
            return
        default:
            break
        }

        switch result {
        case .success(let rel?):
            availableRelease = rel
            lastCheckOutcome = .none
            phase = .ready(rel)
            let isSkipped = appController?.config.skippedVersion == rel.version
            if effectiveUserInitiated {
                presentUpdateWindow()
            } else if allowAutomaticPrompt && !isSkipped && !autoPromptedVersions.contains(rel.version) {
                autoPromptedVersions.insert(rel.version)
                presentUpdateWindow()
            }
        case .success(nil):
            availableRelease = nil
            lastCheckOutcome = .upToDate
            phase = .idle
            if effectiveUserInitiated {
                ToastHUD.show(
                    L10n.tr("已是最新版本 v\(UpdateChecker.currentVersion)", "Up to date (v\(UpdateChecker.currentVersion))", in: lang),
                    symbol: "checkmark"
                )
            }
        case .failure(let err):
            if let prev = previousRelease {
                phase = .ready(prev)
            } else {
                lastCheckOutcome = .failed(err.localizedDescription)
                phase = .idle
            }
            if effectiveUserInitiated {
                ToastHUD.show(
                    L10n.tr("检查更新失败：\(err.localizedDescription)", "Update check failed: \(err.localizedDescription)", in: lang),
                    symbol: "exclamationmark.circle",
                    duration: 2.6
                )
            }
        }
    }

    public var canInstallInPlace: Bool {
        OTABundleValidator.canInstallInPlace(bundleURL: Bundle.main.bundleURL)
    }

    public func startOTAInstall(for release: UpdateReleaseInfo) {
        guard !phase.isBusy else { return }
        guard release.supportsInAppOTA, let zipURL = release.zipURL, let shaURL = release.zipSHA256URL else {
            openManualDownload(for: release)
            return
        }
        guard canInstallInPlace else {
            openManualDownload(for: release)
            return
        }
        let readyBeforeDownload = confirmReadyToInstallHandler?() ?? appController?.confirmReadyForOTAInstall() ?? true
        guard readyBeforeDownload else {
            phase = .ready(release)
            return
        }

        installGeneration &+= 1
        let myGen = installGeneration
        let targetAppURL = Bundle.main.bundleURL.standardizedFileURL
        phase = .downloading(release: release, progress: 0, writtenBytes: 0, totalBytes: -1)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let stageRoot: URL
            do {
                stageRoot = try Self.makePrivateStagingDirectory()
            } catch {
                if self.installGeneration == myGen {
                    self.phase = .failed(release: release, message: error.localizedDescription)
                }
                return
            }

            do {
                // 1) Fetch authoritative .sha256 sidecar with strict HTTPS redirect validation
                let shaText = try await Self.fetchTrustedText(from: shaURL)
                guard let expectedSHA = OTAChecksumParser.parseSHA256Hex(from: shaText) else {
                    throw NSError(domain: "iSnip.OTA", code: 20, userInfo: [
                        NSLocalizedDescriptionKey: L10n.tr("校验文件格式无效", "Invalid checksum format")
                    ])
                }
                try Task.checkCancellation()

                // 2) Stream ZIP archive to private 0700 staging directory with live progress
                let zipFileURL = stageRoot.appendingPathComponent("iSnip-\(release.version).zip")
                let client = OTADownloadClient(destinationURL: zipFileURL) { [weak self] frac, written, total in
                    Task { @MainActor [weak self] in
                        guard let self, self.installGeneration == myGen,
                              case .downloading(let rel, _, _, _) = self.phase else { return }
                        self.phase = .downloading(release: rel, progress: frac, writtenBytes: written, totalBytes: total)
                    }
                }
                guard self.installGeneration == myGen else {
                    try? FileManager.default.removeItem(at: stageRoot)
                    return
                }
                self.activeDownloadClient = client
                defer {
                    if self.installGeneration == myGen {
                        self.activeDownloadClient = nil
                    }
                }
                _ = try await client.download(from: zipURL)
                try Task.checkCancellation()
                guard self.installGeneration == myGen else {
                    try? FileManager.default.removeItem(at: stageRoot)
                    return
                }

                // 3) Verify SHA-256 + extract + verify bundle metadata/symlinks + verify codesign & TeamID off main thread
                self.phase = .verifying(release: release)
                let stagedAppURL = try await Task.detached(priority: .userInitiated) {
                    try Self.verifyAndExtractArchive(
                        zipFileURL: zipFileURL,
                        expectedSHA256: expectedSHA,
                        expectedVersion: release.version,
                        currentAppURL: targetAppURL,
                        stageRoot: stageRoot
                    )
                }.value
                try Task.checkCancellation()
                guard self.installGeneration == myGen else {
                    try? FileManager.default.removeItem(at: stageRoot)
                    return
                }

                // 4) Re-confirm no protected recording started during download/verify before launching swap script
                let readyBeforeSwap = self.confirmReadyToInstallHandler?() ?? self.appController?.confirmReadyForOTAInstall() ?? true
                guard readyBeforeSwap else {
                    try? FileManager.default.removeItem(at: stageRoot)
                    if self.installGeneration == myGen {
                        self.phase = .ready(release)
                    }
                    return
                }

                // 5) Launch monitored detached atomic swap script and gracefully terminate current process
                self.phase = .installing(release: release)
                self.activeStageRootURL = stageRoot
                OCRWorkerClient.shared.terminateWorkerIfRunning()
                let proc = try Self.launchAtomicSwapScript(
                    oldPID: ProcessInfo.processInfo.processIdentifier,
                    targetAppURL: targetAppURL,
                    stagedAppURL: stagedAppURL,
                    stageRoot: stageRoot,
                    relaunch: true,
                    onUnexpectedExitWhileAlive: { [weak self] exitCode in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.handleSwapScriptExitedWhileAppAlive(
                                generation: myGen,
                                release: release,
                                stageRoot: stageRoot,
                                exitCode: exitCode
                            )
                        }
                    }
                )
                self.activeSwapProcess = proc

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    NSApp.terminate(nil)
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: stageRoot)
                if self.installGeneration == myGen {
                    self.phase = .ready(release)
                }
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                try? FileManager.default.removeItem(at: stageRoot)
                if self.installGeneration == myGen {
                    self.phase = .ready(release)
                }
            } catch {
                try? FileManager.default.removeItem(at: stageRoot)
                if self.installGeneration == myGen {
                    self.phase = .failed(release: release, message: error.localizedDescription)
                }
            }
        }
    }

    public func handleTerminationCancelled() {
        guard case .installing(let release) = phase else { return }
        installGeneration &+= 1
        if let proc = activeSwapProcess {
            activeSwapProcess = nil
            if proc.isRunning {
                proc.terminate()
            }
        }
        if let stageRoot = activeStageRootURL {
            activeStageRootURL = nil
            try? FileManager.default.removeItem(at: stageRoot)
        }
        phase = .failed(
            release: release,
            message: L10n.tr(
                "已取消退出，本次更新尚未安装；结束后可点击「立即更新」重试。",
                "Quit was cancelled; update was not installed. Click Update Now to retry when ready.",
                in: appLanguage
            )
        )
    }

    func handleSwapScriptExitedWhileAppAlive(
        generation: UInt64,
        release: UpdateReleaseInfo,
        stageRoot: URL,
        exitCode: Int32
    ) {
        guard installGeneration == generation, case .installing = phase else { return }
        installGeneration &+= 1
        activeSwapProcess = nil
        activeStageRootURL = nil
        try? FileManager.default.removeItem(at: stageRoot)
        if exitCode == 3 || exitCode == 130 {
            phase = .failed(
                release: release,
                message: L10n.tr(
                    "等待应用退出超时或已取消，更新未安装；可随时点击「立即更新」重试。",
                    "Timed out waiting for app to quit; update was not installed. Click Update Now to retry.",
                    in: appLanguage
                )
            )
        } else {
            phase = .failed(
                release: release,
                message: L10n.tr(
                    "安装更新失败（状态码 \(exitCode)），请重试或前往手动下载。",
                    "Update installation failed (exit code \(exitCode)). Please retry or download manually.",
                    in: appLanguage
                )
            )
        }
    }

    public func cancelDownload() {
        guard !phase.isInstalling else { return }
        installGeneration &+= 1
        activeDownloadClient?.cancel()
        activeDownloadClient = nil
        activeTask?.cancel()
        activeTask = nil
        if let rel = phase.associatedRelease ?? availableRelease {
            phase = .ready(rel)
        } else {
            phase = .idle
        }
    }

    public func skipVersion(_ version: String) {
        appController?.updateConfig { $0.skippedVersion = version }
        dismissWindow()
    }

    public func openManualDownload(for release: UpdateReleaseInfo) {
        let candidate = release.downloadURL ?? release.htmlURL
        if ReleaseAssetSelector.isTrustedHTTPSDownloadURL(candidate) {
            NSWorkspace.shared.open(candidate)
        } else if let fallback = URL(string: "https://github.com/\(UpdateChecker.releaseRepo)/releases") {
            NSWorkspace.shared.open(fallback)
        }
        dismissWindow()
    }

    public func dismissWindow() {
        if phase.isBusy && !phase.isInstalling {
            cancelDownload()
        }
        guard !phase.isInstalling else { return }
        if case .failed = phase, let rel = availableRelease {
            phase = .ready(rel)
        }
        guard let win = updateWindow else { return }
        win.orderOut(nil)
        releaseWindowOnNextRunloop(win)
    }

    private func presentUpdateWindow() {
        if case .failed = phase, let rel = availableRelease {
            phase = .ready(rel)
        }
        NSApp.activate(ignoringOtherApps: true)
        if let existing = updateWindow {
            applyTheme(appController?.config.theme ?? .follow, to: existing)
            existing.orderFrontRegardless()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 452, height: 396),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = L10n.tr("软件更新", "Software Update", in: appLanguage)
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.center()
        applyTheme(appController?.config.theme ?? .follow, to: win)
        win.contentView = NSHostingView(rootView: OTAUpdateCardView(manager: self))
        self.updateWindow = win

        if let oldObs = windowCloseObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self, weak win] _ in
            Task { @MainActor [weak self, weak win] in
                guard let self, let win else { return }
                if self.phase.isBusy && !self.phase.isInstalling {
                    self.cancelDownload()
                } else if case .failed = self.phase, let rel = self.availableRelease {
                    self.phase = .ready(rel)
                }
                self.releaseWindowOnNextRunloop(win)
            }
        }

        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    private func releaseWindowOnNextRunloop(_ win: NSWindow) {
        DispatchQueue.main.async { [weak self, weak win] in
            MainActor.assumeIsolated {
                guard let self, let win, self.updateWindow === win, !win.isVisible else { return }
                win.contentView = nil
                self.updateWindow = nil
                if let obs = self.windowCloseObserver {
                    NotificationCenter.default.removeObserver(obs)
                    self.windowCloseObserver = nil
                }
                MemoryReclaimer.schedule()
            }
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

    // MARK: - Verification & Atomic Install Engine

    private nonisolated static func makePrivateStagingDirectory() throws -> URL {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Caches", isDirectory: true)
        let otaBase = caches
            .appendingPathComponent("io.zzusec.airsnip", isDirectory: true)
            .appendingPathComponent("ota", isDirectory: true)
        try fm.createDirectory(at: otaBase, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let staleCutoff = Date().addingTimeInterval(-24 * 60 * 60)
        if let existing = try? fm.contentsOfDirectory(
            at: otaBase,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in existing where entry.lastPathComponent.hasPrefix("stage-") {
                let attrs = try? fm.attributesOfItem(atPath: entry.path)
                let mtime = (attrs?[.modificationDate] as? Date)
                    ?? (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let mtime, mtime < staleCutoff {
                    try? fm.removeItem(at: entry)
                }
            }
        }

        let stage = otaBase.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return stage
    }

    private nonisolated static func fetchTrustedText(from url: URL) async throws -> String {
        guard ReleaseAssetSelector.isTrustedHTTPSDownloadURL(url) else {
            throw NSError(domain: "iSnip.OTA", code: 19, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("拒绝不受信任的校验文件地址。", "Rejected untrusted checksum URL.")
            ])
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        let delegate = OTATrustedRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("iSnip/\(UpdateChecker.currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "iSnip.OTA", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("无法获取校验文件（HTTP \(http.statusCode)）", "Failed to fetch checksum (HTTP \(http.statusCode))")
            ])
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    nonisolated static func verifyAndExtractArchive(
        zipFileURL: URL,
        expectedSHA256: String,
        expectedVersion: String,
        currentAppURL: URL,
        stageRoot: URL
    ) throws -> URL {
        let hashOK = try OTAChecksumParser.verifyFileSHA256(at: zipFileURL, expectedHex: expectedSHA256)
        guard hashOK else {
            throw NSError(domain: "iSnip.OTA", code: 21, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("更新包 SHA-256 校验未通过，文件可能损坏或被篡改。", "SHA-256 checksum verification failed.")
            ])
        }

        let extractDir = stageRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(
            at: extractDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipFileURL.path, extractDir.path])

        let candidateApp = extractDir.appendingPathComponent("iSnip.app")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidateApp.path, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "iSnip.OTA", code: 22, userInfo: [
                NSLocalizedDescriptionKey: L10n.tr("解压后的更新包内未找到 iSnip.app。", "iSnip.app was not found inside the update archive.")
            ])
        }

        try OTABundleValidator.validateBundleMetadata(
            appURL: candidateApp,
            expectedBundleID: Bundle.main.bundleIdentifier ?? "io.zzusec.airsnip",
            expectedVersion: expectedVersion
        )

        // Verify code signature integrity of the extracted bundle
        try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", candidateApp.path])

        // Fail-closed TeamIdentifier verification preserving TCC grants
        let currentTeam = readTeamIdentifierStatus(of: currentAppURL)
        let candidateTeam = readTeamIdentifierStatus(of: candidateApp)
        try OTABundleValidator.validateTeamCompatibility(current: currentTeam, candidate: candidateTeam)

        return candidateApp
    }

    @discardableResult
    nonisolated static func launchAtomicSwapScript(
        oldPID: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        stageRoot: URL,
        relaunch: Bool,
        onUnexpectedExitWhileAlive: (@Sendable (Int32) -> Void)? = nil
    ) throws -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            OTAInstallScriptBuilder.atomicSwapScript,
            "isnip-ota-swap",
            "\(oldPID)",
            targetAppURL.path,
            stagedAppURL.path,
            stageRoot.path,
            relaunch ? "1" : "0"
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        if relaunch, let onUnexpectedExitWhileAlive {
            proc.terminationHandler = { finished in
                onUnexpectedExitWhileAlive(finished.terminationStatus)
            }
        }
        try proc.run()
        if !relaunch {
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw NSError(domain: "iSnip.OTA", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: "Atomic swap script exited with status \(proc.terminationStatus)"
                ])
            }
        }
        return proc
    }

    /// Runs a helper subprocess and drains stderr BEFORE `waitUntilExit()` to eliminate pipe-buffer deadlocks.
    private nonisolated static func runProcess(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let stderrPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        try proc.run()
        try? stderrPipe.fileHandleForWriting.close()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        try? stderrPipe.fileHandleForReading.close()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "iSnip.OTA", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: errText.isEmpty ? "\(path) failed (\(proc.terminationStatus))" : errText
            ])
        }
    }

    private nonisolated static func readTeamIdentifierStatus(of appURL: URL) -> OTATeamIdentifierStatus {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", appURL.path]
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            try? errPipe.fileHandleForWriting.close()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            try? errPipe.fileHandleForReading.close()
            proc.waitUntilExit()
            let text = String(data: errData, encoding: .utf8) ?? ""
            return OTABundleValidator.parseCodesignTeamOutput(text, exitStatus: proc.terminationStatus)
        } catch {
            return .readFailed
        }
    }

    /// Offline end-to-end OTA verification against a temporary copy of the running `.app` bundle.
    public nonisolated static func runSelfTest() -> Bool {
        let currentApp = Bundle.main.bundleURL.standardizedFileURL
        guard currentApp.path.hasSuffix(".app"),
              FileManager.default.fileExists(atPath: currentApp.path) else {
            fputs("[ota-self-test] FAIL: must run from a built .app bundle\n", stderr)
            return false
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("isnip-ota-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        do {
            try FileManager.default.createDirectory(
                at: tempRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let zipURL = tempRoot.appendingPathComponent("iSnip-test.zip")
            try runProcess("/usr/bin/ditto", arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", currentApp.path, zipURL.path])
            let sha = try OTAChecksumParser.computeFileSHA256Hex(at: zipURL)

            let stageRoot = tempRoot.appendingPathComponent("stage", isDirectory: true)
            try FileManager.default.createDirectory(
                at: stageRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let stagedApp = try verifyAndExtractArchive(
                zipFileURL: zipURL,
                expectedSHA256: sha,
                expectedVersion: UpdateChecker.currentVersion,
                currentAppURL: currentApp,
                stageRoot: stageRoot
            )

            let simulatedTarget = tempRoot.appendingPathComponent("Installed-iSnip.app")
            try FileManager.default.createDirectory(at: simulatedTarget, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: simulatedTarget.appendingPathComponent("stale-marker"))

            try launchAtomicSwapScript(
                oldPID: 0,
                targetAppURL: simulatedTarget,
                stagedAppURL: stagedApp,
                stageRoot: stageRoot,
                relaunch: false
            )

            guard !FileManager.default.fileExists(atPath: simulatedTarget.appendingPathComponent("stale-marker").path),
                  FileManager.default.isExecutableFile(atPath: simulatedTarget.appendingPathComponent("Contents/MacOS/iSnip").path),
                  !FileManager.default.fileExists(atPath: stageRoot.path) else {
                fputs("[ota-self-test] FAIL: post-swap verification failed\n", stderr)
                return false
            }
            try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", simulatedTarget.path])

            // IS-22: Verify swap script clean abort when old PID stays alive and receives SIGTERM (cancelled quit)
            let cancelStageRoot = tempRoot.appendingPathComponent("stage-cancel", isDirectory: true)
            let cancelStagedApp = cancelStageRoot.appendingPathComponent("iSnip.app", isDirectory: true)
            try FileManager.default.createDirectory(at: cancelStagedApp, withIntermediateDirectories: true)
            let livePID = ProcessInfo.processInfo.processIdentifier
            let waitProc = try launchAtomicSwapScript(
                oldPID: livePID,
                targetAppURL: simulatedTarget,
                stagedAppURL: cancelStagedApp,
                stageRoot: cancelStageRoot,
                relaunch: true
            )
            Thread.sleep(forTimeInterval: 0.15)
            waitProc.terminate()
            waitProc.waitUntilExit()
            guard waitProc.terminationStatus == 130,
                  !FileManager.default.fileExists(atPath: cancelStageRoot.path),
                  FileManager.default.isExecutableFile(atPath: simulatedTarget.appendingPathComponent("Contents/MacOS/iSnip").path) else {
                fputs("[ota-self-test] FAIL: cancelled-quit wait abort did not clean up or touched target (code \(waitProc.terminationStatus))\n", stderr)
                return false
            }

            print("[ota-self-test] PASS: zip + SHA-256 + ditto + codesign + TeamID + atomic swap + cancel recovery verified (v\(UpdateChecker.currentVersion))")
            return true
        } catch {
            fputs("[ota-self-test] FAIL: \(error.localizedDescription)\n", stderr)
            return false
        }
    }
}

private struct OTAUpdateCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var manager: OTAUpdateManager

    private var lang: AppLanguage { manager.appLanguage }
    private var isDark: Bool { colorScheme == .dark }
    private var primaryText: Color { isDark ? Color(red: 0.96, green: 0.96, blue: 0.97) : Color(red: 0.09, green: 0.09, blue: 0.11) }
    private var secondaryText: Color { isDark ? Color(red: 0.64, green: 0.64, blue: 0.68) : Color(red: 0.42, green: 0.42, blue: 0.46) }
    private var cardBg: Color { isDark ? Color(red: 0.12, green: 0.12, blue: 0.14) : Color.white }
    private var hairline: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08) }

    var body: some View {
        let release = manager.phase.associatedRelease ?? manager.availableRelease
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("发现 iSnip 新版本", "A New Version of iSnip Is Available", in: lang))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(primaryText)
                    if let release {
                        HStack(spacing: 6) {
                            Text("v\(UpdateChecker.currentVersion)")
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundColor(secondaryText)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(secondaryText)
                            Text("v\(release.version)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(primaryText)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
                                )
                        }
                    }
                }
                Spacer()
            }

            ScrollView {
                Text(formattedNotes(release?.body))
                    .font(.system(size: 12.5))
                    .foregroundColor(primaryText.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(hairline, lineWidth: 1)
                    )
            )

            statusSection
            actionBar(for: release)
        }
        .padding(.horizontal, 20)
        .padding(.top, 26)
        .padding(.bottom, 18)
        .frame(width: 452, height: 396)
    }

    @ViewBuilder
    private var statusSection: some View {
        switch manager.phase {
        case .downloading(_, let progress, let written, let total):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: total > 0 ? progress : nil)
                    .progressViewStyle(.linear)
                HStack {
                    Text(L10n.tr("正在下载更新包…", "Downloading update…", in: lang))
                        .font(.system(size: 11.5))
                        .foregroundColor(secondaryText)
                    Spacer()
                    Text(byteProgressText(written: written, total: total))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(secondaryText)
                }
            }
        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("正在校验 SHA-256 与代码签名…", "Verifying SHA-256 and code signature…", in: lang))
                    .font(.system(size: 12))
                    .foregroundColor(secondaryText)
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("校验通过，正在安装并重启 iSnip…", "Verified. Installing and relaunching iSnip…", in: lang))
                    .font(.system(size: 12))
                    .foregroundColor(secondaryText)
            }
        case .failed(_, let message):
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(.red)
                .lineLimit(3)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func actionBar(for release: UpdateReleaseInfo?) -> some View {
        HStack(spacing: 10) {
            if let release, !manager.phase.isBusy {
                Button(L10n.tr("跳过此版本", "Skip Version", in: lang)) {
                    manager.skipVersion(release.version)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundColor(secondaryText)
            }

            Spacer()

            if manager.phase.isInstalling {
                // Irreversible atomic swap phase: omit cancel button so install cannot be corrupted mid-swap
                EmptyView()
            } else if manager.phase.isBusy {
                Button(L10n.tr("取消", "Cancel", in: lang)) {
                    manager.cancelDownload()
                }
                .keyboardShortcut(.cancelAction)
            } else {
                Button(L10n.tr("稍后提醒", "Remind Later", in: lang)) {
                    manager.dismissWindow()
                }
                .keyboardShortcut(.cancelAction)

                if let release {
                    let directOTA = release.supportsInAppOTA && manager.canInstallInPlace
                    Button(directOTA
                           ? L10n.tr("立即更新", "Update Now", in: lang)
                           : L10n.tr("前往下载", "Download…", in: lang)) {
                        manager.startOTAInstall(for: release)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func formattedNotes(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return L10n.tr("本次更新包含稳定性改进与性能优化。", "This release includes stability improvements and performance optimizations.", in: lang)
        }
        return trimmed
    }

    private func byteProgressText(written: Int64, total: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        let w = fmt.string(fromByteCount: max(0, written))
        if total > 0 {
            let t = fmt.string(fromByteCount: total)
            let pct = Int((Double(written) / Double(total) * 100.0).rounded())
            return "\(w) / \(t) (\(pct)%)"
        }
        return w
    }
}
