import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import AirSnipCore

public struct ScreenRecordingTarget {
    public let screen: NSScreen
    /// Region in `screen`'s local top-down point coordinates (`(0,0)` = top-left of `screen`).
    public let regionTopDown: ASRect
    public let isFullScreen: Bool
    /// Optional `CGWindowID` for isolated desktop-independent window recording (`Azayaka` / `QuickRecorder` style).
    public let windowID: UInt32?

    public init(
        screen: NSScreen,
        regionTopDown: ASRect,
        isFullScreen: Bool = false,
        windowID: UInt32? = nil
    ) {
        self.screen = screen
        self.regionTopDown = regionTopDown
        self.isFullScreen = isFullScreen
        self.windowID = (windowID ?? 0) != 0 ? windowID : nil
    }
}

public struct ScreenRecordingOutcome: Sendable {
    public let temporaryFileURL: URL
    public let format: RecordingFormat
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double
    public let hadAudioTrack: Bool
}

/// Thread-safe `AVAssetWriter` pipeline encapsulating H.264 video + single-track 48 kHz stereo AAC audio,
/// pause/resume PTS normalization, static-screen heartbeat frame retention, and optional MP4 → GIF conversion.
public final class RecordingAssetWriterPipeline: @unchecked Sendable {
    public enum AudioRoutingMode: Sendable {
        case none
        case systemOnly
        case microphoneOnly
        case mixedSystemAndMicrophone
    }

    public let tempVideoURL: URL
    public let outputFormat: RecordingFormat
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let fps: Int
    public let backingScale: Double
    public let audioMode: AudioRoutingMode
    public let usesAlphaChannel: Bool

    private let writerQueue = DispatchQueue(label: "io.zzusec.airsnip.recorder.writer", qos: .userInteractive)
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let ringMixer = StereoAudioRingMixer()

    // Writer-queue-isolated timeline state
    private var sessionStarted: Bool = false
    private var sessionStartPTS: CMTime = .invalid
    private var isPaused: Bool = false
    private var pauseBeganHostPTS: CMTime = .invalid
    private var lastResumeHostPTS: CMTime = .invalid
    private var completedPauseRanges: [(start: CMTime, end: CMTime)] = []
    private var accumulatedPauseOffset: CMTime = .zero
    private var lastVideoPTS: CMTime = .invalid
    private var nextMinAudioPTS: CMTime = .invalid
    private var lastMicSampleHostSeconds: Double?
    private var lastSafePixelBuffer: CVPixelBuffer?
    private var hasPendingActiveFrame: Bool = false
    private var appendedVideoFrameCount: Int = 0
    private var isFinalized: Bool = false

    public init(
        tempVideoURL: URL,
        outputFormat: RecordingFormat,
        pixelWidth: Int,
        pixelHeight: Int,
        fps: Int,
        quality: RecordingQuality,
        backingScale: Double,
        audioMode: AudioRoutingMode,
        preserveAlpha: Bool = false
    ) throws {
        self.tempVideoURL = tempVideoURL
        self.outputFormat = outputFormat
        self.pixelWidth = max(2, pixelWidth & ~1)
        self.pixelHeight = max(2, pixelHeight & ~1)
        self.fps = max(10, min(60, fps))
        self.backingScale = max(1.0, backingScale)
        self.audioMode = outputFormat.supportsAudio ? audioMode : .none

        try? FileManager.default.removeItem(at: tempVideoURL)
        try FileManager.default.createDirectory(
            at: tempVideoURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let containerType: AVFileType = (outputFormat == .mov) ? .mov : .mp4
        do {
            self.assetWriter = try AVAssetWriter(outputURL: tempVideoURL, fileType: containerType)
        } catch {
            throw ScreenRecordingError.writerInitializationFailed(error.localizedDescription)
        }

        let baseBitrate = RecordingVideoSpec.targetBitrate(
            width: self.pixelWidth,
            height: self.pixelHeight,
            fps: self.fps,
            quality: quality
        )
        let colorProps: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]

        let videoSettings: [String: Any]
        if outputFormat == .mov {
            let hevcBitrate = max(1_000_000, Int((Double(baseBitrate) * 0.74).rounded()))
            let hevcAlphaSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
                AVVideoWidthKey: self.pixelWidth,
                AVVideoHeightKey: self.pixelHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(Double(hevcBitrate) * 1.2),
                    AVVideoExpectedSourceFrameRateKey: self.fps,
                    AVVideoMaxKeyFrameIntervalKey: self.fps * 2,
                ],
                AVVideoColorPropertiesKey: colorProps,
            ]
            if preserveAlpha && assetWriter.canApply(outputSettings: hevcAlphaSettings, forMediaType: .video) {
                videoSettings = hevcAlphaSettings
                self.usesAlphaChannel = true
            } else {
                videoSettings = [
                    AVVideoCodecKey: AVVideoCodecType.hevc,
                    AVVideoWidthKey: self.pixelWidth,
                    AVVideoHeightKey: self.pixelHeight,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: hevcBitrate,
                        AVVideoExpectedSourceFrameRateKey: self.fps,
                        AVVideoMaxKeyFrameIntervalKey: self.fps * 2,
                    ],
                    AVVideoColorPropertiesKey: colorProps,
                ]
                self.usesAlphaChannel = false
            }
        } else {
            self.usesAlphaChannel = false
            videoSettings = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: self.pixelWidth,
                AVVideoHeightKey: self.pixelHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: baseBitrate,
                    AVVideoExpectedSourceFrameRateKey: self.fps,
                    AVVideoMaxKeyFrameIntervalKey: self.fps * 2,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
                AVVideoColorPropertiesKey: colorProps,
            ]
        }

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(vInput) else {
            throw ScreenRecordingError.writerInitializationFailed("Cannot add H.264 video writer input")
        }
        assetWriter.add(vInput)
        self.videoInput = vInput

        let sourceBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: self.pixelWidth,
            kCVPixelBufferHeightKey as String: self.pixelHeight,
        ]
        self.pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourceBufferAttrs
        )

        if self.audioMode != .none {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: StereoAudioRingMixer.targetSampleRate,
                AVNumberOfChannelsKey: StereoAudioRingMixer.channels,
                AVEncoderBitRateKey: 192_000,
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if assetWriter.canAdd(aInput) {
                assetWriter.add(aInput)
                self.audioInput = aInput
            } else {
                self.audioInput = nil
            }
        } else {
            self.audioInput = nil
        }

        guard assetWriter.startWriting() else {
            throw ScreenRecordingError.writerInitializationFailed(
                assetWriter.error?.localizedDescription ?? "AVAssetWriter.startWriting() returned false"
            )
        }
    }

    private func isHostPTSWithinPausedWindow(_ hostPTS: CMTime) -> Bool {
        guard hostPTS.isValid else { return true }
        if isPaused {
            return true
        }
        if pauseBeganHostPTS.isValid && CMTimeCompare(hostPTS, pauseBeganHostPTS) >= 0 {
            return true
        }
        if lastResumeHostPTS.isValid && CMTimeCompare(hostPTS, lastResumeHostPTS) < 0 {
            return true
        }
        for range in completedPauseRanges {
            if CMTimeCompare(hostPTS, range.start) >= 0 && CMTimeCompare(hostPTS, range.end) < 0 {
                return true
            }
        }
        return false
    }

    public func setPaused(_ paused: Bool, atHostPTS hostPTS: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        writerQueue.async { [weak self] in
            guard let self, !self.isFinalized else { return }
            if paused {
                guard !self.isPaused else { return }
                self.isPaused = true
                self.pauseBeganHostPTS = hostPTS
                self.hasPendingActiveFrame = false
            } else {
                guard self.isPaused else { return }
                self.isPaused = false
                if self.pauseBeganHostPTS.isValid && hostPTS.isValid {
                    let delta = CMTimeSubtract(hostPTS, self.pauseBeganHostPTS)
                    if CMTimeGetSeconds(delta) > 0 {
                        self.accumulatedPauseOffset = CMTimeAdd(self.accumulatedPauseOffset, delta)
                        self.completedPauseRanges.append((start: self.pauseBeganHostPTS, end: hostPTS))
                    }
                }
                self.pauseBeganHostPTS = .invalid
                if hostPTS.isValid {
                    self.lastResumeHostPTS = hostPTS
                }
                self.hasPendingActiveFrame = false
                self.ringMixer.reset()
            }
        }
    }

    /// Appends a live video `CVPixelBuffer` at `hostPTS` (or refreshes heartbeat when `pixelBuffer == nil` on `.idle`).
    /// Strictly discards any pixel buffer captured while paused or prior to the latest resume timestamp.
    public func appendVideoFrame(pixelBuffer: CVPixelBuffer?, hostPTS: CMTime) {
        writerQueue.async { [weak self] in
            guard let self, !self.isFinalized, hostPTS.isValid else { return }
            if self.isHostPTSWithinPausedWindow(hostPTS) {
                return
            }
            guard self.assetWriter.status == .writing else { return }

            let adjustedPTS = CMTimeSubtract(hostPTS, self.accumulatedPauseOffset)
            if let pb = pixelBuffer {
                if !self.sessionStarted {
                    self.sessionStarted = true
                    self.sessionStartPTS = adjustedPTS
                    self.nextMinAudioPTS = adjustedPTS
                    self.assetWriter.startSession(atSourceTime: adjustedPTS)
                }
                let minStep = CMTime(value: 1, timescale: CMTimeScale(max(120, self.fps * 4)))
                var targetPTS = adjustedPTS
                if self.lastVideoPTS.isValid && CMTimeCompare(targetPTS, CMTimeAdd(self.lastVideoPTS, minStep)) < 0 {
                    self.lastSafePixelBuffer = pb
                    self.hasPendingActiveFrame = true
                    return
                }
                if targetPTS.timescale != 60000 {
                    targetPTS = CMTimeConvertScale(targetPTS, timescale: 60000, method: .default)
                }
                if self.lastVideoPTS.isValid && CMTimeCompare(targetPTS, self.lastVideoPTS) <= 0 {
                    self.lastSafePixelBuffer = pb
                    self.hasPendingActiveFrame = true
                    return
                }
                self.lastSafePixelBuffer = pb
                if self.videoInput.isReadyForMoreMediaData {
                    if self.pixelBufferAdaptor.append(pb, withPresentationTime: targetPTS) {
                        self.lastVideoPTS = targetPTS
                        self.appendedVideoFrameCount += 1
                        self.hasPendingActiveFrame = false
                    } else {
                        self.hasPendingActiveFrame = true
                    }
                } else {
                    self.hasPendingActiveFrame = true
                }
            } else if self.sessionStarted,
                      let lastPB = self.lastSafePixelBuffer,
                      self.lastVideoPTS.isValid {
                // Static screen `.idle` tick: flush unwritten active frame immediately or emit periodic >=0.5s heartbeat
                let elapsed = CMTimeGetSeconds(CMTimeSubtract(adjustedPTS, self.lastVideoPTS))
                if (self.hasPendingActiveFrame || elapsed >= 0.5) && self.videoInput.isReadyForMoreMediaData {
                    let targetPTS = CMTimeConvertScale(adjustedPTS, timescale: 60000, method: .default)
                    if CMTimeCompare(targetPTS, self.lastVideoPTS) > 0,
                       self.pixelBufferAdaptor.append(lastPB, withPresentationTime: targetPTS) {
                        self.lastVideoPTS = targetPTS
                        self.appendedVideoFrameCount += 1
                        self.hasPendingActiveFrame = false
                    }
                }
            }
        }
    }

    public func appendSystemAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self, !self.isFinalized, self.sessionStarted, !self.isPaused else { return }
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard rawPTS.isValid else { return }
            if self.lastResumeHostPTS.isValid && CMTimeCompare(rawPTS, self.lastResumeHostPTS) < 0 {
                return
            }
            switch self.audioMode {
            case .none, .microphoneOnly:
                return
            case .mixedSystemAndMicrophone:
                guard let stereo = StereoAudioRingMixer.extractInterleavedStereo48k(from: sampleBuffer),
                      !stereo.isEmpty else {
                    return
                }
                self.ringMixer.pushInterleavedStereo(stereo)
                let nowSec = CMTimeGetSeconds(rawPTS)
                let micUnavailableOrStalled: Bool = {
                    guard let lastMicSec = self.lastMicSampleHostSeconds else { return true }
                    guard nowSec.isFinite else { return false }
                    return (nowSec - lastMicSec) > 0.15
                }()
                if micUnavailableOrStalled,
                   let aInput = self.audioInput,
                   aInput.isReadyForMoreMediaData {
                    let drained = self.ringMixer.drainBufferedSystemAudio()
                    let drainedFrames = drained.count / 2
                    if drainedFrames > 0 {
                        let currentFrames = stereo.count / 2
                        let backstepFrames = max(0, drainedFrames - currentFrames)
                        let drainPTS = CMTimeSubtract(
                            rawPTS,
                            CMTime(value: CMTimeValue(backstepFrames), timescale: 48_000)
                        )
                        self.appendNormalizedStereo48k(drained, rawHostPTS: drainPTS, to: aInput)
                    }
                }
            case .systemOnly:
                guard let aInput = self.audioInput, aInput.isReadyForMoreMediaData else { return }
                guard let stereo = StereoAudioRingMixer.extractInterleavedStereo48k(from: sampleBuffer),
                      !stereo.isEmpty else {
                    return
                }
                self.appendNormalizedStereo48k(stereo, rawHostPTS: rawPTS, to: aInput)
            }
        }
    }

    public func appendMicrophoneSampleBuffer(_ sampleBuffer: CMSampleBuffer, convertedHostPTS: CMTime) {
        writerQueue.async { [weak self] in
            guard let self, !self.isFinalized, convertedHostPTS.isValid else { return }
            guard self.audioMode == .microphoneOnly || self.audioMode == .mixedSystemAndMicrophone else { return }
            guard var stereo = StereoAudioRingMixer.extractInterleavedStereo48k(from: sampleBuffer),
                  !stereo.isEmpty else {
                return
            }
            let hostSec = CMTimeGetSeconds(convertedHostPTS)
            if hostSec.isFinite {
                self.lastMicSampleHostSeconds = hostSec
            }
            guard self.sessionStarted, !self.isPaused else { return }
            if self.lastResumeHostPTS.isValid && CMTimeCompare(convertedHostPTS, self.lastResumeHostPTS) < 0 {
                return
            }
            guard let aInput = self.audioInput, aInput.isReadyForMoreMediaData else { return }
            if self.audioMode == .mixedSystemAndMicrophone {
                self.ringMixer.mixIntoMicrophone(&stereo, systemGain: 0.85)
            }
            self.appendNormalizedStereo48k(stereo, rawHostPTS: convertedHostPTS, to: aInput)
        }
    }

    /// Direct interleaved stereo injection helper (used by automated pipeline verification tests).
    public func appendRawInterleavedAudioForTesting(
        systemStereo: [Float]? = nil,
        micStereo: [Float]? = nil,
        hostPTS: CMTime
    ) {
        writerQueue.async { [weak self] in
            guard let self, !self.isFinalized, self.sessionStarted, !self.isPaused, hostPTS.isValid else { return }
            if self.lastResumeHostPTS.isValid && CMTimeCompare(hostPTS, self.lastResumeHostPTS) < 0 {
                return
            }
            if let mic = micStereo, !mic.isEmpty {
                let sec = CMTimeGetSeconds(hostPTS)
                if sec.isFinite {
                    self.lastMicSampleHostSeconds = sec
                }
            }
            if let sys = systemStereo, !sys.isEmpty {
                if self.audioMode == .mixedSystemAndMicrophone {
                    self.ringMixer.pushInterleavedStereo(sys)
                    if micStereo == nil || micStereo?.isEmpty == true {
                        let nowSec = CMTimeGetSeconds(hostPTS)
                        let micStalled: Bool = {
                            guard let lastMicSec = self.lastMicSampleHostSeconds else { return true }
                            guard nowSec.isFinite else { return false }
                            return (nowSec - lastMicSec) > 0.15
                        }()
                        if micStalled, let aInput = self.audioInput, aInput.isReadyForMoreMediaData {
                            let drained = self.ringMixer.drainBufferedSystemAudio()
                            let drainedFrames = drained.count / 2
                            if drainedFrames > 0 {
                                let currentFrames = sys.count / 2
                                let backstepFrames = max(0, drainedFrames - currentFrames)
                                let drainPTS = CMTimeSubtract(
                                    hostPTS,
                                    CMTime(value: CMTimeValue(backstepFrames), timescale: 48_000)
                                )
                                self.appendNormalizedStereo48k(drained, rawHostPTS: drainPTS, to: aInput)
                            }
                        }
                    }
                } else if self.audioMode == .systemOnly,
                          let aInput = self.audioInput,
                          aInput.isReadyForMoreMediaData {
                    self.appendNormalizedStereo48k(sys, rawHostPTS: hostPTS, to: aInput)
                }
            }
            if var mic = micStereo,
               !mic.isEmpty,
               (self.audioMode == .microphoneOnly || self.audioMode == .mixedSystemAndMicrophone),
               let aInput = self.audioInput,
               aInput.isReadyForMoreMediaData {
                if self.audioMode == .mixedSystemAndMicrophone {
                    self.ringMixer.mixIntoMicrophone(&mic, systemGain: 0.85)
                }
                self.appendNormalizedStereo48k(mic, rawHostPTS: hostPTS, to: aInput)
            }
        }
    }

    private func appendNormalizedStereo48k(
        _ stereo: [Float],
        rawHostPTS: CMTime,
        to aInput: AVAssetWriterInput
    ) {
        var samplesToWrite = stereo
        var frameCount = samplesToWrite.count / 2
        guard frameCount > 0 else { return }
        var adjustedPTS = CMTimeSubtract(rawHostPTS, accumulatedPauseOffset)
        if CMTimeCompare(adjustedPTS, sessionStartPTS) < 0 {
            return
        }
        adjustedPTS = CMTimeConvertScale(adjustedPTS, timescale: 48_000, method: .default)
        if nextMinAudioPTS.isValid && CMTimeCompare(adjustedPTS, nextMinAudioPTS) < 0 {
            let lagSec = CMTimeGetSeconds(CMTimeSubtract(nextMinAudioPTS, adjustedPTS))
            if lagSec > 1.0 {
                return
            }
            if lagSec > 0.12 && frameCount > 4 {
                // Smoothly trim leading samples with a micro-crossfade to pull `nextMinAudioPTS` back to wall-clock PTS
                // without periodic whole-packet drop pops (`lagSec > 0.25` sawtooth deadlock).
                let targetLagFrames = Int(0.05 * StereoAudioRingMixer.targetSampleRate)
                let lagFrames = max(0, Int((lagSec * StereoAudioRingMixer.targetSampleRate).rounded()))
                let excessFrames = max(1, lagFrames - targetLagFrames)
                let maxTrim = max(1, (lagSec > 0.30) ? (frameCount * 3 / 4) : (frameCount / 2))
                let trimFrames = min(excessFrames, min(maxTrim, frameCount - 2))
                if trimFrames > 0 {
                    let remFrames = frameCount - trimFrames
                    var trimmed = Array(samplesToWrite[(trimFrames * 2)..<(frameCount * 2)])
                    let fadeFrames = min(32, remFrames)
                    if fadeFrames > 1 {
                        let startL = samplesToWrite[0]
                        let startR = samplesToWrite[1]
                        for i in 0..<fadeFrames {
                            let alpha = Float(i) / Float(fadeFrames)
                            trimmed[i * 2] = startL * (1.0 - alpha) + trimmed[i * 2] * alpha
                            trimmed[i * 2 + 1] = startR * (1.0 - alpha) + trimmed[i * 2 + 1] * alpha
                        }
                    }
                    samplesToWrite = trimmed
                    frameCount = remFrames
                }
            }
            adjustedPTS = nextMinAudioPTS
        }
        guard let outSB = StereoAudioRingMixer.makeStereo48kSampleBuffer(
            interleavedStereo: samplesToWrite,
            presentationTimeStamp: adjustedPTS
        ) else {
            return
        }
        if aInput.append(outSB) {
            let chunkDuration = CMTime(value: CMTimeValue(frameCount), timescale: 48_000)
            nextMinAudioPTS = CMTimeAdd(adjustedPTS, chunkDuration)
        }
    }

    public typealias GIFConverter = @Sendable (
        _ mp4URL: URL,
        _ gifURL: URL,
        _ backingScale: Double,
        _ maxLongEdge: Int,
        _ targetFPS: Double
    ) async throws -> Void

    public func finalize(
        stopHostPTS: CMTime = CMClockGetTime(CMClockGetHostTimeClock()),
        gifConverter: GIFConverter? = nil
    ) async throws -> ScreenRecordingOutcome {
        let writerResult: Result<(duration: Double, hadAudio: Bool), Error> = await withCheckedContinuation { cont in
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: .failure(ScreenRecordingError.noFramesCaptured))
                    return
                }
                if self.isFinalized {
                    cont.resume(returning: .failure(ScreenRecordingError.noFramesCaptured))
                    return
                }
                self.isFinalized = true

                // Account for remaining paused interval if stopped while paused
                if self.isPaused && self.pauseBeganHostPTS.isValid && stopHostPTS.isValid {
                    let delta = CMTimeSubtract(stopHostPTS, self.pauseBeganHostPTS)
                    if CMTimeGetSeconds(delta) > 0 {
                        self.accumulatedPauseOffset = CMTimeAdd(self.accumulatedPauseOffset, delta)
                        self.completedPauseRanges.append((start: self.pauseBeganHostPTS, end: stopHostPTS))
                    }
                    self.isPaused = false
                }
                self.hasPendingActiveFrame = false

                guard self.sessionStarted, self.appendedVideoFrameCount > 0, self.assetWriter.status == .writing else {
                    self.assetWriter.cancelWriting()
                    try? FileManager.default.removeItem(at: self.tempVideoURL)
                    cont.resume(returning: .failure(ScreenRecordingError.noFramesCaptured))
                    return
                }

                // Append final static tail frame using ONLY the pre-pause / active-session safe frame
                if let lastPB = self.lastSafePixelBuffer, self.lastVideoPTS.isValid, stopHostPTS.isValid {
                    var finalPTS = CMTimeConvertScale(
                        CMTimeSubtract(stopHostPTS, self.accumulatedPauseOffset),
                        timescale: 60000,
                        method: .default
                    )
                    let minFrameStep = CMTime(value: CMTimeValue(60000 / max(1, self.fps)), timescale: 60000)
                    if self.appendedVideoFrameCount == 1
                        && CMTimeCompare(finalPTS, CMTimeAdd(self.lastVideoPTS, minFrameStep)) < 0 {
                        finalPTS = CMTimeAdd(self.lastVideoPTS, minFrameStep)
                    }
                    let minTailDelta = CMTime(value: 1500, timescale: 60000)
                    if CMTimeCompare(finalPTS, CMTimeAdd(self.lastVideoPTS, minTailDelta)) >= 0,
                       self.videoInput.isReadyForMoreMediaData {
                        if self.pixelBufferAdaptor.append(lastPB, withPresentationTime: finalPTS) {
                            self.lastVideoPTS = finalPTS
                            self.appendedVideoFrameCount += 1
                        }
                    }
                }

                let totalDuration = max(
                    1.0 / Double(self.fps),
                    CMTimeGetSeconds(CMTimeSubtract(self.lastVideoPTS, self.sessionStartPTS))
                )
                let hadAudio = (self.audioInput != nil)
                self.lastSafePixelBuffer = nil
                self.ringMixer.reset()
                self.videoInput.markAsFinished()
                self.audioInput?.markAsFinished()

                self.assetWriter.finishWriting {
                    if self.assetWriter.status == .completed {
                        cont.resume(returning: .success((duration: totalDuration, hadAudio: hadAudio)))
                    } else {
                        let msg = self.assetWriter.error?.localizedDescription ?? "AVAssetWriter finishWriting failed"
                        try? FileManager.default.removeItem(at: self.tempVideoURL)
                        cont.resume(returning: .failure(ScreenRecordingError.writerInitializationFailed(msg)))
                    }
                }
            }
        }

        let (duration, hadAudio) = try writerResult.get()
        if outputFormat == .gif {
            let gifURL = tempVideoURL.deletingPathExtension().appendingPathExtension("gif")
            let convert = gifConverter ?? { mp4, gif, scale, maxEdge, fps in
                try await AnimatedGIFEncoder.convertMP4ToGIF(
                    mp4URL: mp4,
                    to: gif,
                    backingScale: scale,
                    maxLongEdge: maxEdge,
                    targetFPS: fps
                )
            }
            do {
                try await convert(tempVideoURL, gifURL, backingScale, 1280, 14.0)
                let attrs = try? FileManager.default.attributesOfItem(atPath: gifURL.path)
                let gifSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard gifSize > 0 else {
                    throw ScreenRecordingError.gifConversionFailed("Empty GIF output")
                }
                try? FileManager.default.removeItem(at: tempVideoURL)
                return ScreenRecordingOutcome(
                    temporaryFileURL: gifURL,
                    format: .gif,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    durationSeconds: duration,
                    hadAudioTrack: false
                )
            } catch {
                try? FileManager.default.removeItem(at: gifURL)
                throw ScreenRecordingError.gifConversionFailedPreservingSource(
                    message: error.localizedDescription,
                    preservedMP4URL: tempVideoURL
                )
            }
        }

        return ScreenRecordingOutcome(
            temporaryFileURL: tempVideoURL,
            format: outputFormat,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            durationSeconds: duration,
            hadAudioTrack: hadAudio
        )
    }

    public func cancel() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume()
                    return
                }
                self.isFinalized = true
                self.lastSafePixelBuffer = nil
                self.hasPendingActiveFrame = false
                self.ringMixer.reset()
                if self.assetWriter.status == .writing {
                    self.assetWriter.cancelWriting()
                }
                try? FileManager.default.removeItem(at: self.tempVideoURL)
                cont.resume()
            }
        }
    }
}

/// Live macOS `ScreenCaptureKit` + optional `AVCaptureSession` microphone recorder.
public final class ScreenRecordingEngine: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isIsolatedWindowCapture: Bool
    public let microphoneFallbackNotice: String?

    private let streamQueue = DispatchQueue(label: "io.zzusec.airsnip.recorder.scstream", qos: .userInteractive)
    private let micQueue = DispatchQueue(label: "io.zzusec.airsnip.recorder.mic", qos: .userInteractive)
    private let pipeline: RecordingAssetWriterPipeline
    private var scStream: SCStream?
    private var micSession: AVCaptureSession?
    public var onStreamStoppedUnexpectedly: (@MainActor @Sendable (Error) -> Void)?

    public init(
        target: ScreenRecordingTarget,
        recordingConfig: RecordingConfig,
        excludingWindowNumbers: Set<Int>
    ) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenRecordingError.permissionDenied
        }
        guard target.regionTopDown.width >= 16 && target.regionTopDown.height >= 16 else {
            throw ScreenRecordingError.regionTooSmall
        }
        guard let displayID = target.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            throw ScreenRecordingError.displayNotFound
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = shareable.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenRecordingError.displayNotFound
        }

        let matchedSCWindow: SCWindow?
        if let wantedWinID = target.windowID {
            var candidate = shareable.windows.first(where: { $0.windowID == wantedWinID })
            if candidate == nil {
                let allShareable = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                candidate = allShareable?.windows.first(where: { $0.windowID == wantedWinID })
            }
            guard let scWin = candidate, scWin.isOnScreen else {
                throw NSError(
                    domain: "iSnip.ScreenRecording",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: L10n.tr(
                            "目标录制窗口已关闭或最小化，请重新选择窗口",
                            "The target window was closed or minimized. Please select a window again."
                        )
                    ]
                )
            }
            matchedSCWindow = scWin
        } else {
            matchedSCWindow = nil
        }
        let isolatedWindow = (matchedSCWindow != nil)
        self.isIsolatedWindowCapture = isolatedWindow

        let fallbackScale = max(1.0, Double(target.screen.backingScaleFactor))
        let filter: SCContentFilter
        let scale: Double
        let sourcePointWidth: Double
        let sourcePointHeight: Double

        if let scWin = matchedSCWindow {
            let winFilter = SCContentFilter(desktopIndependentWindow: scWin)
            let filterScale = Double(winFilter.pointPixelScale)
            scale = max(1.0, filterScale > 0.5 ? filterScale : fallbackScale)
            let rect = (winFilter.contentRect.width > 1 && winFilter.contentRect.height > 1)
                ? winFilter.contentRect
                : scWin.frame
            guard rect.width >= 16 && rect.height >= 16 else {
                throw NSError(
                    domain: "iSnip.ScreenRecording",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: L10n.tr(
                            "目标录制窗口已关闭或最小化，请重新选择窗口",
                            "The target window was closed or minimized. Please select a window again."
                        )
                    ]
                )
            }
            sourcePointWidth = Double(rect.width)
            sourcePointHeight = Double(rect.height)
            filter = winFilter
        } else {
            let excludedWindows = shareable.windows.filter { excludingWindowNumbers.contains(Int($0.windowID)) }
            filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)
            scale = fallbackScale
            sourcePointWidth = target.regionTopDown.width
            sourcePointHeight = target.regionTopDown.height
        }

        let dims = RecordingVideoSpec.evenPixelDimensions(
            pointWidth: sourcePointWidth,
            pointHeight: sourcePointHeight,
            scale: scale,
            maxLongEdge: 3840
        )
        self.pixelWidth = dims.width
        self.pixelHeight = dims.height

        let wantSystemAudio = recordingConfig.format.supportsAudio && recordingConfig.captureSystemAudio
        var wantMic = recordingConfig.format.supportsAudio && recordingConfig.captureMicrophone
        var micNotice: String?

        var preparedMicSession: AVCaptureSession?
        if wantMic {
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            var granted = (auth == .authorized)
            if auth == .notDetermined {
                granted = await AVCaptureDevice.requestAccess(for: .audio)
            }
            if !granted {
                wantMic = false
                micNotice = L10n.tr("麦克风未授权，已仅录制画面/系统音", "Microphone not authorized; recording without mic")
            } else if let micDevice = AVCaptureDevice.default(for: .audio) {
                let session = AVCaptureSession()
                session.beginConfiguration()
                if let input = try? AVCaptureDeviceInput(device: micDevice), session.canAddInput(input) {
                    session.addInput(input)
                    let audioOut = AVCaptureAudioDataOutput()
                    audioOut.audioSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: StereoAudioRingMixer.targetSampleRate,
                        AVNumberOfChannelsKey: StereoAudioRingMixer.channels,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    if session.canAddOutput(audioOut) {
                        session.addOutput(audioOut)
                        session.commitConfiguration()
                        preparedMicSession = session
                    } else {
                        session.commitConfiguration()
                        wantMic = false
                    }
                } else {
                    session.commitConfiguration()
                    wantMic = false
                    micNotice = L10n.tr("无法打开麦克风设备", "Unable to access microphone device")
                }
            } else {
                wantMic = false
                micNotice = L10n.tr("未检测到麦克风设备", "No microphone detected")
            }
        }
        self.microphoneFallbackNotice = micNotice

        let audioRouting: RecordingAssetWriterPipeline.AudioRoutingMode
        switch (wantSystemAudio, wantMic) {
        case (false, false): audioRouting = .none
        case (true, false):  audioRouting = .systemOnly
        case (false, true):  audioRouting = .microphoneOnly
        case (true, true):   audioRouting = .mixedSystemAndMicrophone
        }

        let effectiveFPS = (recordingConfig.format == .gif) ? 15 : recordingConfig.frameRate.rawValue
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-recordings", isDirectory: true)
        let tempExt = (recordingConfig.format == .mov) ? "mov" : "mp4"
        let tempVideo = tempDir.appendingPathComponent("rec-\(UUID().uuidString).\(tempExt)")
        let wantAlpha = isolatedWindow && (recordingConfig.format == .mov)

        let builtPipeline = try RecordingAssetWriterPipeline(
            tempVideoURL: tempVideo,
            outputFormat: recordingConfig.format,
            pixelWidth: dims.width,
            pixelHeight: dims.height,
            fps: effectiveFPS,
            quality: recordingConfig.quality,
            backingScale: scale,
            audioMode: audioRouting,
            preserveAlpha: wantAlpha
        )
        self.pipeline = builtPipeline
        self.micSession = preparedMicSession
        super.init()

        let streamCfg = SCStreamConfiguration()
        if isolatedWindow {
            streamCfg.ignoreShadowsSingleWindow = true
            streamCfg.shouldBeOpaque = !builtPipeline.usesAlphaChannel
        } else if !target.isFullScreen {
            streamCfg.sourceRect = target.regionTopDown.cgRect
        }
        streamCfg.width = dims.width
        streamCfg.height = dims.height
        streamCfg.pixelFormat = kCVPixelFormatType_32BGRA
        streamCfg.colorSpaceName = CGColorSpace.sRGB
        streamCfg.showsCursor = recordingConfig.showCursor
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effectiveFPS))
        streamCfg.queueDepth = 6
        streamCfg.capturesAudio = wantSystemAudio
        if wantSystemAudio {
            streamCfg.sampleRate = 48_000
            streamCfg.channelCount = 2
            streamCfg.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: streamCfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        if wantSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: streamQueue)
        }
        self.scStream = stream

        if let session = preparedMicSession,
           let audioOut = session.outputs.compactMap({ $0 as? AVCaptureAudioDataOutput }).first {
            audioOut.setSampleBufferDelegate(self, queue: micQueue)
        }
    }

    public func start() async throws {
        if let session = micSession, !session.isRunning {
            micQueue.async {
                session.startRunning()
            }
        }
        do {
            try await scStream?.startCapture()
        } catch {
            if let session = micSession, session.isRunning {
                micQueue.async { session.stopRunning() }
            }
            await pipeline.cancel()
            throw error
        }
    }

    public func updateExcludedWindows(_ excludingWindowNumbers: Set<Int>, target: ScreenRecordingTarget) async {
        guard !isIsolatedWindowCapture,
              let stream = scStream,
              let displayID = target.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return
        }
        if let shareable = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let scDisplay = shareable.displays.first(where: { $0.displayID == displayID }) {
            let excluded = shareable.windows.filter { excludingWindowNumbers.contains(Int($0.windowID)) }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            try? await stream.updateContentFilter(filter)
        }
    }

    public func setPaused(_ paused: Bool) {
        pipeline.setPaused(paused)
    }

    public func stop() async throws -> ScreenRecordingOutcome {
        let stopPTS = CMClockGetTime(CMClockGetHostTimeClock())
        if let stream = scStream {
            scStream = nil
            try? await stream.stopCapture()
        }
        if let session = micSession {
            micSession = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                micQueue.async {
                    if session.isRunning {
                        session.stopRunning()
                    }
                    cont.resume()
                }
            }
        }
        return try await pipeline.finalize(stopHostPTS: stopPTS)
    }

    public func cancel() async {
        if let stream = scStream {
            scStream = nil
            try? await stream.stopCapture()
        }
        if let session = micSession {
            micSession = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                micQueue.async {
                    if session.isRunning {
                        session.stopRunning()
                    }
                    cont.resume()
                }
            }
        }
        await pipeline.cancel()
    }

    // MARK: - SCStreamOutput

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        switch outputType {
        case .screen:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let attachments = attachmentsArray.first,
                  let statusRaw = attachments[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw) else {
                return
            }
            switch status {
            case .complete:
                if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                    pipeline.appendVideoFrame(pixelBuffer: imageBuffer, hostPTS: pts)
                }
            case .idle:
                pipeline.appendVideoFrame(pixelBuffer: nil, hostPTS: pts)
            default:
                break
            }
        case .audio:
            pipeline.appendSystemAudioSampleBuffer(sampleBuffer)
        default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let callback = onStreamStoppedUnexpectedly
        Task { @MainActor in
            callback?(error)
        }
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let hostClock = CMClockGetHostTimeClock()
        let nowHost = CMClockGetTime(hostClock)
        var hostPTS = nowHost

        if rawPTS.isValid {
            if let syncClock = micSession?.synchronizationClock {
                let converted = CMSyncConvertTime(rawPTS, from: syncClock, to: hostClock)
                if converted.isValid && abs(CMTimeGetSeconds(CMTimeSubtract(converted, nowHost))) <= 2.0 {
                    hostPTS = converted
                }
            } else if abs(CMTimeGetSeconds(CMTimeSubtract(rawPTS, nowHost))) <= 2.0 {
                hostPTS = rawPTS
            }
        }
        pipeline.appendMicrophoneSampleBuffer(sampleBuffer, convertedHostPTS: hostPTS)
    }
}
