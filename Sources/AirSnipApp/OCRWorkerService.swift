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
            if let lang = header.appLanguage {
                L10n.current = lang
            }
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

    /// Vertical chunking threshold (64 MB RGBA) so ultra-tall scrolling captures stay out-of-process
    /// without exceeding IPC frame limits or polluting the menu bar app's resident memory with Vision models.
    private static let maxSingleSliceBytes: Int = 64 * 1024 * 1024
    private static let preferredBandHeight: Int = 4096
    private static let bandOverlapPixels: Int = 256

    private let queue = DispatchQueue(label: "io.zzusec.isnip.ocr-worker", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeUserWaiters = 0
    private var prewarmScheduled = false
    private var isRunningPrewarm = false
    private var inFlightUserToken: AtomicCancelToken?
    private var liveUserTokens: [ObjectIdentifier: AtomicCancelToken] = [:]

    // `workerProcess` is mirrored under `stateLock` ONLY so cross-thread cancellation / shutdown
    // can signal the child process (`terminate()` / `SIGKILL`) to wake blocked `poll()` via kernel peer EOF.
    // Parent-side pipe `FileHandle`s (`stdinPipe`, `stdoutPipe`) are owned and closed EXCLUSIVELY on `queue`
    // to prevent POSIX FD-reuse races while `queue` is inside `poll`/`read`/`write`.
    private var workerProcess: Process?
    private var workerHasServedRequest = false

    // Accessed exclusively on `queue`:
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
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
            let canStartPrewarm = stateLock.withLock { () -> Bool in
                if activeUserWaiters > 0 { return false }
                isRunningPrewarm = true
                return true
            }
            guard canStartPrewarm else { return }
            defer {
                stateLock.withLock { isRunningPrewarm = false }
            }
            guard !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  let warmupImage = LocalVisionOCR.makeWarmupImage() else {
                return
            }
            _ = try? recognizeViaWorkerOnQueue(
                image: warmupImage,
                languagePreference: languagePreference,
                detectBarcodes: true,
                timeoutMs: 90_000,
                shouldAbort: { self.stateLock.withLock { self.activeUserWaiters > 0 } }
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
        let tokenID = ObjectIdentifier(cancelToken)
        let shouldPreemptPrewarm = stateLock.withLock { () -> Bool in
            activeUserWaiters += 1
            liveUserTokens[tokenID] = cancelToken
            return isRunningPrewarm
        }
        if shouldPreemptPrewarm {
            interruptRunningWorkerProcess(forceKill: true)
        }
        defer {
            stateLock.withLock {
                activeUserWaiters = max(0, activeUserWaiters - 1)
                liveUserTokens.removeValue(forKey: tokenID)
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    if cancelToken.isCancelled {
                        _ = stateLock.withLock {
                            liveUserTokens.removeValue(forKey: tokenID)
                        }
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    stateLock.withLock {
                        inFlightUserToken = cancelToken
                    }
                    defer {
                        stateLock.withLock {
                            if inFlightUserToken === cancelToken {
                                inFlightUserToken = nil
                            }
                            liveUserTokens.removeValue(forKey: tokenID)
                        }
                    }

                    let timeoutMs: Int32 = stateLock.withLock { workerHasServedRequest ? 45_000 : 120_000 }
                    do {
                        if let workerResult = try recognizeViaWorkerOnQueue(
                            image: cgImage,
                            languagePreference: languagePreference,
                            detectBarcodes: detectBarcodes,
                            timeoutMs: timeoutMs,
                            shouldAbort: { cancelToken.isCancelled }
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
                            detectBarcodes: detectBarcodes,
                            shouldCancel: { cancelToken.isCancelled }
                        )
                        if cancelToken.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: fallback)
                        }
                    } catch {
                        if cancelToken.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
            let shouldInterrupt = stateLock.withLock { () -> Bool in
                if inFlightUserToken === cancelToken {
                    return true
                }
                if !liveUserTokens.isEmpty && liveUserTokens.values.allSatisfy({ $0.isCancelled }) {
                    return true
                }
                return false
            }
            if shouldInterrupt {
                interruptRunningWorkerProcess(forceKill: true)
            }
        }
    }

    /// Terminates any running worker subprocess immediately without closing parent-side pipe FDs off `queue`
    /// (safe to call synchronously from `applicationWillTerminate` or OTA update).
    public func terminateWorkerIfRunning() {
        interruptRunningWorkerProcess(forceKill: true)
        queue.async { [self] in
            closeWorkerPipesOnQueue(terminateProcess: false)
        }
    }

    /// Cross-thread safe process termination: signals ONLY the child `Process` so the kernel closes
    /// the peer ends of `stdin`/`stdout`, waking any blocked `poll()` on `queue` cleanly with `EOF`/`EPIPE`.
    private func interruptRunningWorkerProcess(forceKill: Bool) {
        let proc = stateLock.withLock { workerProcess }
        guard let proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        if forceKill && pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    // MARK: - Serial `queue`-isolated Worker Transport & Vertical Band Chunking

    private func recognizeViaWorkerOnQueue(
        image: CGImage,
        languagePreference: String,
        detectBarcodes: Bool,
        timeoutMs: Int32,
        shouldAbort: () -> Bool
    ) throws -> OCRRecognitionResult? {
        if shouldAbort() {
            throw CancellationError()
        }
        let (pixels, ov1) = image.width.multipliedReportingOverflow(by: image.height)
        let (totalBytes, ov2) = pixels.multipliedReportingOverflow(by: 4)
        let needsChunking = ov1 || ov2 || totalBytes > Self.maxSingleSliceBytes

        if !needsChunking {
            return try sendSingleSliceOnQueue(
                image: image,
                languagePreference: languagePreference,
                detectBarcodes: detectBarcodes,
                timeoutMs: timeoutMs,
                shouldAbort: shouldAbort
            )
        }

        let (rowBytes, rowOverflow) = image.width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, rowBytes > 0, rowBytes <= Self.maxSingleSliceBytes else {
            return nil
        }

        let bandHeight = min(Self.preferredBandHeight, max(512, Self.maxSingleSliceBytes / rowBytes))
        let overlap = min(Self.bandOverlapPixels, bandHeight / 4)
        let step = max(1, bandHeight - overlap)

        var bandRects: [CGRect] = []
        var y = 0
        while y < image.height {
            let h = min(bandHeight, image.height - y)
            bandRects.append(CGRect(x: 0, y: y, width: image.width, height: h))
            if y + h >= image.height { break }
            y += step
        }

        var bandResults: [OCRRecognitionResult] = []
        bandResults.reserveCapacity(bandRects.count)

        for (idx, rect) in bandRects.enumerated() {
            if shouldAbort() {
                throw CancellationError()
            }
            let sliceTimeout: Int32 = (idx == 0) ? timeoutMs : 45_000
            let sliceOutcome: OCRRecognitionResult? = try autoreleasepool {
                guard let cropped = image.cropping(to: rect) else {
                    return nil
                }
                return try sendSingleSliceOnQueue(
                    image: cropped,
                    languagePreference: languagePreference,
                    detectBarcodes: detectBarcodes,
                    timeoutMs: sliceTimeout,
                    shouldAbort: shouldAbort
                )
            }
            if shouldAbort() {
                throw CancellationError()
            }
            guard let sliceResult = sliceOutcome else {
                return nil
            }
            bandResults.append(sliceResult)
        }

        return Self.mergeVerticalBandResults(bandResults)
    }

    /// Returns `nil` only for transport/spawn failures (eligible for in-process fallback).
    /// Throws `CancellationError` if aborted, or `NSError` when Vision explicitly returned an error.
    private func sendSingleSliceOnQueue(
        image: CGImage,
        languagePreference: String,
        detectBarcodes: Bool,
        timeoutMs: Int32,
        shouldAbort: () -> Bool
    ) throws -> OCRRecognitionResult? {
        if !sigPipeIgnored {
            signal(SIGPIPE, SIG_IGN)
            sigPipeIgnored = true
        }
        if shouldAbort() {
            throw CancellationError()
        }
        guard let rgba = OCRWorkerImageCodec.extractRGBA(from: image) else {
            return nil
        }
        let header = OCRWorkerRequestHeader(
            width: image.width,
            height: image.height,
            languagePreference: languagePreference,
            detectBarcodes: detectBarcodes,
            appLanguage: L10n.current
        )

        for attempt in 0..<2 {
            if shouldAbort() {
                closeWorkerPipesOnQueue(terminateProcess: true)
                throw CancellationError()
            }
            guard let handles = ensureWorkerRunningOnQueue() else {
                closeWorkerPipesOnQueue(terminateProcess: true)
                return nil
            }
            if OCRWorkerPipeIO.writeRequestFrame(
                fd: handles.inFD,
                header: header,
                rgbaData: rgba,
                timeoutMs: 15_000
            ), let response = OCRWorkerPipeIO.readResponseFrame(fd: handles.outFD, timeoutMs: timeoutMs) {
                stateLock.withLock { workerHasServedRequest = true }
                if shouldAbort() {
                    throw CancellationError()
                }
                if let errMsg = response.errorMessage, !errMsg.isEmpty {
                    throw NSError(domain: "iSnip.OCR", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: errMsg
                    ])
                }
                return response.recognitionResult
            }
            closeWorkerPipesOnQueue(terminateProcess: true)
            if shouldAbort() {
                throw CancellationError()
            }
            if attempt == 1 { break }
        }
        return nil
    }

    private func ensureWorkerRunningOnQueue() -> (inFD: Int32, outFD: Int32)? {
        if let proc = stateLock.withLock({ workerProcess }),
           proc.isRunning,
           let inPipe = stdinPipe,
           let outPipe = stdoutPipe {
            return (inPipe.fileHandleForWriting.fileDescriptor, outPipe.fileHandleForReading.fileDescriptor)
        }

        closeWorkerPipesOnQueue(terminateProcess: true)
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
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            return nil
        }
        // Close child-side ends in parent so EOF propagates cleanly.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        stdinPipe = inPipe
        stdoutPipe = outPipe
        stateLock.withLock {
            workerProcess = proc
            workerHasServedRequest = false
        }
        return (inPipe.fileHandleForWriting.fileDescriptor, outPipe.fileHandleForReading.fileDescriptor)
    }

    private func closeWorkerPipesOnQueue(terminateProcess: Bool) {
        let proc = stateLock.withLock { () -> Process? in
            let p = workerProcess
            workerProcess = nil
            workerHasServedRequest = false
            return p
        }
        let inPipe = stdinPipe
        let outPipe = stdoutPipe
        stdinPipe = nil
        stdoutPipe = nil

        if let inPipe { try? inPipe.fileHandleForWriting.close() }
        if let outPipe { try? outPipe.fileHandleForReading.close() }
        if terminateProcess, let proc, proc.isRunning {
            let pid = proc.processIdentifier
            proc.terminate()
            if pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private static func mergeVerticalBandResults(_ results: [OCRRecognitionResult]) -> OCRRecognitionResult {
        guard !results.isEmpty else {
            return OCRRecognitionResult(rawText: "", paragraphText: "")
        }
        if results.count == 1 {
            return results[0]
        }

        var mergedBarcodes: [String] = []
        var accumulatedLines: [String] = []

        for band in results {
            for code in band.barcodes where !code.isEmpty && !mergedBarcodes.contains(code) {
                mergedBarcodes.append(code)
            }
            let trimmedBand = band.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedBand.isEmpty {
                continue
            }
            let bandLines = band.rawText.components(separatedBy: "\n")
            if accumulatedLines.isEmpty {
                accumulatedLines = bandLines
                continue
            }
            appendDeduplicatedOverlapLines(bandLines, into: &accumulatedLines)
        }

        let mergedRawText = accumulatedLines.joined(separator: "\n")
        let mergedParagraphText = OCRLinesJoiner.mergeWrappedParagraphs(mergedRawText)
        return OCRRecognitionResult(
            rawText: mergedRawText,
            paragraphText: mergedParagraphText,
            barcodes: mergedBarcodes
        )
    }

    private static func appendDeduplicatedOverlapLines(_ nextLines: [String], into accLines: inout [String]) {
        guard !nextLines.isEmpty else { return }
        let windowSize = 24
        let accTailStart = max(0, accLines.count - windowSize)
        let nextHeadLimit = min(nextLines.count, windowSize)

        var bestMatch: (aIdx: Int, bIdx: Int, runLen: Int, nonEmptyCount: Int, charScore: Int)?

        for aIdx in accTailStart..<accLines.count {
            let aNorm0 = accLines[aIdx].trimmingCharacters(in: .whitespaces)
            for bIdx in 0..<min(nextHeadLimit, 4) {
                let bNorm0 = nextLines[bIdx].trimmingCharacters(in: .whitespaces)
                guard aNorm0 == bNorm0 else { continue }

                var runLen = 0
                var nonEmptyCount = 0
                var charScore = 0
                while (aIdx + runLen) < accLines.count
                        && (bIdx + runLen) < nextHeadLimit {
                    let an = accLines[aIdx + runLen].trimmingCharacters(in: .whitespaces)
                    let bn = nextLines[bIdx + runLen].trimmingCharacters(in: .whitespaces)
                    guard an == bn else { break }
                    runLen += 1
                    if !an.isEmpty {
                        nonEmptyCount += 1
                        charScore += an.count
                    }
                }
                guard nonEmptyCount > 0 else { continue }

                let trailingAfterMatch = accLines.count - (aIdx + runLen)
                let isExactSeam = (trailingAfterMatch == 0 && bIdx == 0)
                let isNearSeamAnchor = (trailingAfterMatch <= 2 && bIdx <= 2 && (nonEmptyCount >= 2 || charScore >= 6))
                guard isExactSeam || isNearSeamAnchor else { continue }

                if let prev = bestMatch {
                    if nonEmptyCount > prev.nonEmptyCount
                        || (nonEmptyCount == prev.nonEmptyCount && charScore > prev.charScore) {
                        bestMatch = (aIdx, bIdx, runLen, nonEmptyCount, charScore)
                    }
                } else {
                    bestMatch = (aIdx, bIdx, runLen, nonEmptyCount, charScore)
                }
            }
        }

        if let match = bestMatch {
            if match.aIdx + match.runLen < accLines.count {
                accLines.removeSubrange((match.aIdx + match.runLen)..<accLines.count)
            }
            if match.bIdx + match.runLen < nextLines.count {
                accLines.append(contentsOf: nextLines[(match.bIdx + match.runLen)..<nextLines.count])
            }
        } else {
            accLines.append(contentsOf: nextLines)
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
