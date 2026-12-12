import CoreGraphics
import Darwin
import Foundation
import AirSnipCore

/// Thread-safe cancellation token bridging Swift Task cancellation into synchronous GCD queues.
private final class AtomicCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

/// Out-of-process offline Vision OCR worker (`--ocr-worker`).
/// Hosts Apple Vision's Espresso/BNNS model allocations in a short-lived child process that
/// exits automatically after 25s of idle time, returning 50-140 MB of resident model memory to macOS.
public enum OCRWorkerProcess {
    public static let idleExitTimeoutMs: Int32 = 25_000

    public static func runMainLoop() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let responseFD = dup(STDOUT_FILENO)
        guard responseFD >= 0 else { _exit(1) }

        // Redirect stdout to /dev/null so stray Vision/CoreML diagnostic logs cannot corrupt binary IPC frames.
        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            dup2(devNull, STDOUT_FILENO)
            close(devNull)
        }

        while let (header, rgbaData) = OCRWorkerPipeIO.readRequestFrame(
            fd: STDIN_FILENO,
            idleTimeoutMs: idleExitTimeoutMs
        ) {
            let responseFrame: Data? = autoreleasepool {
                guard let image = OCRWorkerImageCodec.makeCGImage(
                    rgba: rgbaData,
                    width: header.width,
                    height: header.height
                ) else {
                    return try? OCRWorkerFrameCodec.encodeResponse(
                        OCRWorkerResponsePayload(errorMessage: L10n.tr("无法解码待识别图片。", "Unable to decode image for OCR."))
                    )
                }
                do {
                    let result = try LocalVisionOCR.recognizeDetailed(
                        cgImage: image,
                        languagePreference: header.languagePreference,
                        detectBarcodes: header.detectBarcodes
                    )
                    return try? OCRWorkerFrameCodec.encodeResponse(OCRWorkerResponsePayload(result: result))
                } catch {
                    return try? OCRWorkerFrameCodec.encodeResponse(
                        OCRWorkerResponsePayload(errorMessage: error.localizedDescription)
                    )
                }
            }

            guard let responseFrame, OCRWorkerPipeIO.writeAll(fd: responseFD, data: responseFrame, timeoutMs: 10_000) else {
                break
            }
        }

        close(responseFD)
        _exit(0)
    }
}

/// Main-process client managing the on-demand `--ocr-worker` subprocess.
/// Keeps Vision neural models completely out of the menu bar app's resident footprint while
/// transparently falling back to in-process recognition if the worker cannot be spawned.
public final class OCRWorkerClient: @unchecked Sendable {
    public static let shared = OCRWorkerClient()

    private let queue = DispatchQueue(label: "io.zzusec.isnip.ocr-worker", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeUserWaiters = 0
    private var prewarmScheduled = false

    // Protected by `stateLock` so `terminateWorkerIfRunning()` can immediately terminate a hung child
    // during app shutdown or OTA update without waiting behind a blocked `queue`.
    private var workerProcess: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var workerHasServedRequest = false
    private var sigPipeIgnored = false

    private init() {}

    public func scheduleBackgroundPrewarm(languagePreference: String = "auto", delaySeconds: TimeInterval = 2.5) {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let shouldSchedule = stateLock.withLock { () -> Bool in
            if prewarmScheduled { return false }
            prewarmScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        queue.asyncAfter(deadline: .now() + delaySeconds) { [self] in
            defer {
                stateLock.withLock { prewarmScheduled = false }
            }
            let busy = stateLock.withLock { activeUserWaiters > 0 }
            guard !busy,
                  !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  let warmupImage = LocalVisionOCR.makeWarmupImage() else {
                return
            }
            _ = try? sendLocked(
                image: warmupImage,
                languagePreference: languagePreference,
                detectBarcodes: true,
                timeoutMs: 90_000
            )
        }
    }

    public func recognizeDetailed(
        cgImage: CGImage,
        languagePreference: String = "auto",
        detectBarcodes: Bool = true
    ) async throws -> OCRRecognitionResult {
        if cgImage.width <= 2 || cgImage.height <= 2 {
            return OCRRecognitionResult(rawText: "", paragraphText: "")
        }
        try Task.checkCancellation()
        let cancelToken = AtomicCancelToken()
        stateLock.withLock { activeUserWaiters += 1 }
        defer {
            stateLock.withLock { activeUserWaiters = max(0, activeUserWaiters - 1) }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    if cancelToken.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let timeoutMs: Int32 = stateLock.withLock { workerHasServedRequest ? 45_000 : 120_000 }
                    do {
                        if let workerResult = try sendLocked(
                            image: cgImage,
                            languagePreference: languagePreference,
                            detectBarcodes: detectBarcodes,
                            timeoutMs: timeoutMs
                        ) {
                            if cancelToken.isCancelled {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(returning: workerResult)
                            }
                            return
                        }
                        if cancelToken.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        let fallback = try LocalVisionOCR.recognizeDetailed(
                            cgImage: cgImage,
                            languagePreference: languagePreference,
                            detectBarcodes: detectBarcodes
                        )
                        continuation.resume(returning: fallback)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    /// Synchronously tears down the worker subprocess immediately (safe to call from `applicationWillTerminate` / OTA).
    public func terminateWorkerIfRunning() {
        teardownWorker(terminateProcess: true)
    }

    /// Returns `nil` only for transport/spawn failures (eligible for in-process fallback).
    /// Throws when Vision explicitly returned an error (preserving exact user-facing diagnostics).
    private func sendLocked(
        image: CGImage,
        languagePreference: String,
        detectBarcodes: Bool,
        timeoutMs: Int32
    ) throws -> OCRRecognitionResult? {
        if !sigPipeIgnored {
            signal(SIGPIPE, SIG_IGN)
            sigPipeIgnored = true
        }
        guard let rgba = OCRWorkerImageCodec.extractRGBA(from: image) else {
            return nil
        }
        let header = OCRWorkerRequestHeader(
            width: image.width,
            height: image.height,
            languagePreference: languagePreference,
            detectBarcodes: detectBarcodes
        )
        guard let requestFrame = try? OCRWorkerFrameCodec.encodeRequest(header: header, rgbaData: rgba) else {
            return nil
        }

        for attempt in 0..<2 {
            guard let handles = ensureWorkerRunning() else {
                teardownWorker(terminateProcess: true)
                return nil
            }
            if OCRWorkerPipeIO.writeAll(fd: handles.inFD, data: requestFrame, timeoutMs: 10_000),
               let response = OCRWorkerPipeIO.readResponseFrame(fd: handles.outFD, timeoutMs: timeoutMs) {
                stateLock.withLock { workerHasServedRequest = true }
                if let errMsg = response.errorMessage, !errMsg.isEmpty {
                    throw NSError(domain: "iSnip.OCR", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: errMsg
                    ])
                }
                return response.recognitionResult
            }
            teardownWorker(terminateProcess: true)
            if attempt == 1 { break }
        }
        return nil
    }

    private func ensureWorkerRunning() -> (inFD: Int32, outFD: Int32)? {
        if let existing = stateLock.withLock({ () -> (Int32, Int32)? in
            guard let proc = workerProcess, proc.isRunning,
                  let inPipe = stdinPipe, let outPipe = stdoutPipe else {
                return nil
            }
            return (inPipe.fileHandleForWriting.fileDescriptor, outPipe.fileHandleForReading.fileDescriptor)
        }) {
            return existing
        }

        teardownWorker(terminateProcess: true)
        guard let execURL = resolveExecutableURL() else {
            return nil
        }

        let proc = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.executableURL = execURL
        proc.arguments = ["--ocr-worker"]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        // Close child-side ends in parent so EOF propagates cleanly.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        stateLock.withLock {
            workerProcess = proc
            stdinPipe = inPipe
            stdoutPipe = outPipe
            workerHasServedRequest = false
        }
        return (inPipe.fileHandleForWriting.fileDescriptor, outPipe.fileHandleForReading.fileDescriptor)
    }

    private func teardownWorker(terminateProcess: Bool) {
        let (proc, inPipe, outPipe) = stateLock.withLock { () -> (Process?, Pipe?, Pipe?) in
            let p = workerProcess
            let ip = stdinPipe
            let op = stdoutPipe
            workerProcess = nil
            stdinPipe = nil
            stdoutPipe = nil
            workerHasServedRequest = false
            return (p, ip, op)
        }
        if let inPipe { try? inPipe.fileHandleForWriting.close() }
        if let outPipe { try? outPipe.fileHandleForReading.close() }
        if terminateProcess, let proc, proc.isRunning {
            proc.terminate()
        }
    }

    private func resolveExecutableURL() -> URL? {
        if let bundleExec = Bundle.main.executableURL,
           FileManager.default.isExecutableFile(atPath: bundleExec.path) {
            return bundleExec
        }
        let arg0 = CommandLine.arguments.first ?? ""
        if !arg0.isEmpty {
            let url = URL(fileURLWithPath: arg0).standardizedFileURL
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }
}
