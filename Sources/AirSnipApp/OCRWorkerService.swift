import CoreGraphics
import Darwin
import Foundation
import AirSnipCore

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

            guard let responseFrame, OCRWorkerPipeIO.writeAll(fd: responseFD, data: responseFrame) else {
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
        stateLock.withLock { activeUserWaiters += 1 }
        defer {
            stateLock.withLock { activeUserWaiters = max(0, activeUserWaiters - 1) }
        }

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    if let workerResult = try sendLocked(
                        image: cgImage,
                        languagePreference: languagePreference,
                        detectBarcodes: detectBarcodes,
                        timeoutMs: workerHasServedRequest ? 45_000 : 120_000
                    ) {
                        continuation.resume(returning: workerResult)
                        return
                    }
                    // Transport / spawn failure -> graceful in-process fallback so OCR always works.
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
    }

    public func terminateWorkerIfRunning() {
        queue.async { [self] in
            teardownWorkerLocked(terminateProcess: true)
        }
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

        // Try once on existing worker; if it had just exited from idle timeout, respawn once cleanly.
        for attempt in 0..<2 {
            guard ensureWorkerRunningLocked(),
                  let inFD = stdinPipe?.fileHandleForWriting.fileDescriptor,
                  let outFD = stdoutPipe?.fileHandleForReading.fileDescriptor else {
                teardownWorkerLocked(terminateProcess: true)
                return nil
            }
            if OCRWorkerPipeIO.writeAll(fd: inFD, data: requestFrame),
               let response = OCRWorkerPipeIO.readResponseFrame(fd: outFD, timeoutMs: timeoutMs) {
                workerHasServedRequest = true
                if let errMsg = response.errorMessage, !errMsg.isEmpty {
                    throw NSError(domain: "iSnip.OCR", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: errMsg
                    ])
                }
                return response.recognitionResult
            }
            teardownWorkerLocked(terminateProcess: true)
            if attempt == 1 { break }
        }
        return nil
    }

    private func ensureWorkerRunningLocked() -> Bool {
        if let proc = workerProcess, proc.isRunning, stdinPipe != nil, stdoutPipe != nil {
            return true
        }
        teardownWorkerLocked(terminateProcess: true)

        guard let execURL = resolveExecutableURL() else {
            return false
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
            return false
        }
        workerProcess = proc
        stdinPipe = inPipe
        stdoutPipe = outPipe
        workerHasServedRequest = false
        return true
    }

    private func teardownWorkerLocked(terminateProcess: Bool) {
        if let inPipe = stdinPipe {
            try? inPipe.fileHandleForWriting.close()
        }
        if let outPipe = stdoutPipe {
            try? outPipe.fileHandleForReading.close()
        }
        if terminateProcess, let proc = workerProcess, proc.isRunning {
            proc.terminate()
        }
        workerProcess = nil
        stdinPipe = nil
        stdoutPipe = nil
        workerHasServedRequest = false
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
