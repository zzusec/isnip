import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ScreenRecordingError: LocalizedError, Sendable {
    case permissionDenied
    case displayNotFound
    case regionTooSmall
    case writerInitializationFailed(String)
    case noFramesCaptured
    case gifConversionFailed(String)
    case gifConversionFailedPreservingSource(message: String, preservedMP4URL: URL)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L10n.tr("缺少屏幕录制权限", "Screen Recording permission required")
        case .displayNotFound:
            return L10n.tr("未找到目标显示器", "Target display not found")
        case .regionTooSmall:
            return L10n.tr("录制区域过小", "Recording area is too small")
        case .writerInitializationFailed(let msg):
            return L10n.tr("初始化视频编码器失败：\(msg)", "Failed to initialize video encoder: \(msg)")
        case .noFramesCaptured:
            return L10n.tr("未捕获到有效画面", "No video frames were captured")
        case .gifConversionFailed(let msg):
            return L10n.tr("生成 GIF 失败：\(msg)", "Failed to encode GIF: \(msg)")
        case .gifConversionFailedPreservingSource(let msg, let url):
            return L10n.tr(
                "生成 GIF 失败（MP4 原片已保留于 \(url.lastPathComponent)）：\(msg)",
                "Failed to encode GIF (original MP4 preserved at \(url.lastPathComponent)): \(msg)"
            )
        }
    }
}

public enum RecordingVideoSpec {
    /// Computes H.264-compatible even pixel dimensions (`width & ~1 >= 2`, `height & ~1 >= 2`),
    /// capping the longest edge to `maxLongEdge` while preserving exact aspect ratio.
    public static func evenPixelDimensions(
        pointWidth: Double,
        pointHeight: Double,
        scale: Double,
        maxLongEdge: Int = 3840
    ) -> (width: Int, height: Int) {
        let safeScale = max(1.0, scale.isFinite ? scale : 2.0)
        var rawW = max(2.0, pointWidth * safeScale)
        var rawH = max(2.0, pointHeight * safeScale)
        let cap = Double(max(64, maxLongEdge))
        let longest = max(rawW, rawH)
        if longest > cap {
            let ratio = cap / longest
            rawW *= ratio
            rawH *= ratio
        }
        var evenW = max(2, Int(rawW.rounded()))
        var evenH = max(2, Int(rawH.rounded()))
        if evenW & 1 == 1 { evenW += 1 }
        if evenH & 1 == 1 { evenH += 1 }
        return (evenW, evenH)
    }

    /// Computes target H.264 average bitrate tuned for razor-sharp macOS Retina UI text and code.
    public static func targetBitrate(
        width: Int,
        height: Int,
        fps: Int,
        quality: RecordingQuality
    ) -> Int {
        let pixels = Double(max(2, width) * max(2, height))
        let effectiveFPS = Double(max(10, min(120, fps)))
        // Screen UI with subpixel text benefits from ~0.10–0.16 bpp at 30fps, sublinear scaling at 60fps.
        let fpsFactor = 30.0 + (effectiveFPS - 30.0) * 0.55
        let bpp: Double = (quality == .high) ? 0.145 : 0.085
        let raw = Int((pixels * max(15.0, fpsFactor) * bpp).rounded())
        let minFloor = (quality == .high) ? 2_200_000 : 1_200_000
        let maxCeil = (quality == .high) ? 28_000_000 : 16_000_000
        return max(minFloor, min(maxCeil, raw))
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Real-time thread-safe 48 kHz stereo `Float32` ring buffer & soft-limiting mixer.
/// Allows mixing asynchronous `ScreenCaptureKit` system audio into the steady microphone ADC stream
/// so the output `.mp4` contains a single universal stereo AAC track playable in all browsers & chat apps.
public final class StereoAudioRingMixer: @unchecked Sendable {
    public static let targetSampleRate: Double = 48_000.0
    public static let channels: Int = 2

    private let lock = NSLock()
    private let capacityFrames: Int
    private var ring: [Float]
    private var readFrameIndex: Int = 0
    private var availableFrames: Int = 0

    public init(maxBufferedSeconds: Double = 0.45) {
        let frames = max(2048, Int((Self.targetSampleRate * maxBufferedSeconds).rounded()))
        self.capacityFrames = frames
        self.ring = [Float](repeating: 0, count: frames * Self.channels)
    }

    public var bufferedFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return availableFrames
    }

    public func reset() {
        lock.lock()
        readFrameIndex = 0
        availableFrames = 0
        lock.unlock()
    }

    /// Pushes interleaved stereo `Float32` (`L0, R0, L1, R1, ...`) at 48 kHz.
    /// If the ring buffer is full, drops the oldest excess frames to keep latency bounded.
    public func pushInterleavedStereo(_ samples: [Float]) {
        let frameCount = samples.count / 2
        guard frameCount > 0 else { return }
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            pushInterleavedStereo(base, frameCount: frameCount)
        }
    }

    public func pushInterleavedStereo(_ base: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        let incoming = min(frameCount, capacityFrames)
        let startOffset = (frameCount - incoming) * 2
        let overflow = (availableFrames + incoming) - capacityFrames
        if overflow > 0 {
            readFrameIndex = (readFrameIndex + overflow) % capacityFrames
            availableFrames -= overflow
        }

        var writeIdx = (readFrameIndex + availableFrames) % capacityFrames
        for i in 0..<incoming {
            let src = startOffset + i * 2
            let dst = writeIdx * 2
            ring[dst] = base[src]
            ring[dst + 1] = base[src + 1]
            writeIdx += 1
            if writeIdx == capacityFrames { writeIdx = 0 }
        }
        availableFrames += incoming
    }

    /// Extracts PCM samples from a `CMSampleBuffer` (planar or interleaved `Float32` / `Int16`, mono or stereo),
    /// resamples linearly to 48 kHz if needed, and pushes into the ring buffer.
    public func pushSystemAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let interleaved = Self.extractInterleavedStereo48k(from: sampleBuffer),
              !interleaved.isEmpty else {
            return
        }
        pushInterleavedStereo(interleaved)
    }

    /// Mixes buffered system audio into `micInterleavedStereo` in-place (48 kHz stereo `Float32`),
    /// padding `0.0` seamlessly on underrun and applying a smooth soft limiter to prevent clipping.
    public func mixIntoMicrophone(_ micInterleavedStereo: inout [Float], systemGain: Float = 0.85) {
        let frameCount = micInterleavedStereo.count / 2
        guard frameCount > 0 else { return }

        lock.lock()
        let toRead = min(frameCount, availableFrames)
        var rIdx = readFrameIndex
        for i in 0..<toRead {
            let src = rIdx * 2
            let dst = i * 2
            let mixedL = micInterleavedStereo[dst] + ring[src] * systemGain
            let mixedR = micInterleavedStereo[dst + 1] + ring[src + 1] * systemGain
            micInterleavedStereo[dst] = Self.softLimit(mixedL)
            micInterleavedStereo[dst + 1] = Self.softLimit(mixedR)
            rIdx += 1
            if rIdx == capacityFrames { rIdx = 0 }
        }
        readFrameIndex = rIdx
        availableFrames -= toRead
        lock.unlock()

        if toRead < frameCount {
            for i in toRead..<frameCount {
                let dst = i * 2
                micInterleavedStereo[dst] = Self.softLimit(micInterleavedStereo[dst])
                micInterleavedStereo[dst + 1] = Self.softLimit(micInterleavedStereo[dst + 1])
            }
        }
    }

    /// Drains buffered system audio directly when microphone delivery stalls or disconnects in mixed mode.
    public func drainBufferedSystemAudio(maxFrames: Int? = nil, systemGain: Float = 0.92) -> [Float] {
        lock.lock()
        let count = maxFrames.map { min(max(0, $0), availableFrames) } ?? availableFrames
        guard count > 0 else {
            lock.unlock()
            return []
        }
        var out = [Float](repeating: 0, count: count * 2)
        var rIdx = readFrameIndex
        for i in 0..<count {
            let src = rIdx * 2
            let dst = i * 2
            out[dst] = Self.softLimit(ring[src] * systemGain)
            out[dst + 1] = Self.softLimit(ring[src + 1] * systemGain)
            rIdx += 1
            if rIdx == capacityFrames { rIdx = 0 }
        }
        readFrameIndex = rIdx
        availableFrames -= count
        lock.unlock()
        return out
    }

    @inline(__always)
    public static func softLimit(_ x: Float) -> Float {
        if !x.isFinite { return 0 }
        let threshold: Float = 0.85
        let headroom: Float = 0.15
        let ax = abs(x)
        if ax <= threshold { return x }
        let compressed = threshold + headroom * Float(tanh(Double((ax - threshold) / headroom)))
        return x >= 0 ? min(1.0, compressed) : max(-1.0, -compressed)
    }

    /// Converts an arbitrary LPCM `CMSampleBuffer` (planar/interleaved `Float32`/`Float64` or `Int16`/`Int24`/`Int32`, LE/BE, 1+ channels)
    /// into 48 kHz interleaved stereo `[Float]`.
    public static func extractInterleavedStereo48k(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0,
              let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let bits = Int(asbd.mBitsPerChannel)
        guard (isFloat && (bits == 32 || bits == 64))
            || (isSignedInt && (bits == 16 || bits == 24 || bits == 32)) else {
            return nil
        }

        var blockBuffer: CMBlockBuffer?
        let maxBuffers = isNonInterleaved ? channels : 1
        let ablByteSize = MemoryLayout<AudioBufferList>.size + max(0, maxBuffers - 1) * MemoryLayout<AudioBuffer>.size
        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: ablByteSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablByteSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty else { return nil }

        let defaultSampleBytes = max(1, (bits + 7) / 8)
        let frameStrideBytes: Int = {
            if asbd.mBytesPerFrame > 0 {
                return Int(asbd.mBytesPerFrame)
            }
            return isNonInterleaved ? defaultSampleBytes : (defaultSampleBytes * channels)
        }()
        let sampleStrideBytes = isNonInterleaved ? frameStrideBytes : max(defaultSampleBytes, frameStrideBytes / channels)

        func decodeSample(at base: UnsafeRawPointer) -> Float {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            if isFloat {
                if bits == 32 {
                    let u: UInt32 = isBigEndian
                        ? ((UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3]))
                        : ((UInt32(bytes[3]) << 24) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[1]) << 8) | UInt32(bytes[0]))
                    let f = Float(bitPattern: u)
                    return f.isFinite ? f : 0
                } else {
                    var u: UInt64 = 0
                    if isBigEndian {
                        for k in 0..<8 { u = (u << 8) | UInt64(bytes[k]) }
                    } else {
                        for k in (0..<8).reversed() { u = (u << 8) | UInt64(bytes[k]) }
                    }
                    let d = Double(bitPattern: u)
                    return d.isFinite ? Float(d) : 0
                }
            }
            if bits == 16 {
                let u: UInt16 = isBigEndian
                    ? ((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
                    : ((UInt16(bytes[1]) << 8) | UInt16(bytes[0]))
                return Float(Int16(bitPattern: u)) / 32768.0
            }
            if bits == 24 {
                if sampleStrideBytes >= 4 {
                    let u: UInt32 = isBigEndian
                        ? ((UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3]))
                        : ((UInt32(bytes[3]) << 24) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[1]) << 8) | UInt32(bytes[0]))
                    let s32: Int32 = isAlignedHigh ? Int32(bitPattern: u) : (Int32(bitPattern: u << 8))
                    return Float(s32) / 2147483648.0
                } else {
                    let b0 = UInt32(bytes[0])
                    let b1 = UInt32(bytes[1])
                    let b2 = UInt32(bytes[2])
                    let u24 = isBigEndian ? ((b0 << 16) | (b1 << 8) | b2) : ((b2 << 16) | (b1 << 8) | b0)
                    let signed32 = Int32(bitPattern: u24 << 8) >> 8
                    return Float(signed32) / 8388608.0
                }
            }
            // 32-bit signed integer
            let u: UInt32 = isBigEndian
                ? ((UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3]))
                : ((UInt32(bytes[3]) << 24) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[1]) << 8) | UInt32(bytes[0]))
            return Float(Int32(bitPattern: u)) / 2147483648.0
        }

        var rawStereo = [Float](repeating: 0, count: numFrames * 2)
        if isNonInterleaved {
            guard let leftData = abl[0].mData else { return nil }
            let rightData = (abl.count > 1 && abl[1].mData != nil) ? abl[1].mData! : leftData
            let leftAvail = Int(abl[0].mDataByteSize)
            let rightAvail = (abl.count > 1 && abl[1].mData != nil) ? Int(abl[1].mDataByteSize) : leftAvail
            guard leftAvail >= numFrames * frameStrideBytes, rightAvail >= numFrames * frameStrideBytes else { return nil }
            let lBase = UnsafeRawPointer(leftData)
            let rBase = UnsafeRawPointer(rightData)
            for i in 0..<numFrames {
                rawStereo[i * 2] = decodeSample(at: lBase.advanced(by: i * frameStrideBytes))
                rawStereo[i * 2 + 1] = decodeSample(at: rBase.advanced(by: i * frameStrideBytes))
            }
        } else {
            guard let data = abl[0].mData, Int(abl[0].mDataByteSize) >= numFrames * frameStrideBytes else { return nil }
            let base = UnsafeRawPointer(data)
            for i in 0..<numFrames {
                let framePtr = base.advanced(by: i * frameStrideBytes)
                let l = decodeSample(at: framePtr)
                let r = channels > 1 ? decodeSample(at: framePtr.advanced(by: sampleStrideBytes)) : l
                rawStereo[i * 2] = l
                rawStereo[i * 2 + 1] = r
            }
        }

        let srcRate = asbd.mSampleRate > 1000 ? asbd.mSampleRate : targetSampleRate
        if abs(srcRate - targetSampleRate) < 1.0 {
            return rawStereo
        }

        // Linear resample to 48 kHz stereo
        let outFrames = max(1, Int((Double(numFrames) * targetSampleRate / srcRate).rounded()))
        var resampled = [Float](repeating: 0, count: outFrames * 2)
        let step = Double(max(1, numFrames - 1)) / Double(max(1, outFrames - 1))
        for i in 0..<outFrames {
            let pos = Double(i) * step
            let idx0 = min(numFrames - 1, Int(pos))
            let idx1 = min(numFrames - 1, idx0 + 1)
            let frac = Float(pos - Double(idx0))
            resampled[i * 2] = rawStereo[idx0 * 2] * (1 - frac) + rawStereo[idx1 * 2] * frac
            resampled[i * 2 + 1] = rawStereo[idx0 * 2 + 1] * (1 - frac) + rawStereo[idx1 * 2 + 1] * frac
        }
        return resampled
    }

    /// Creates a 48 kHz interleaved stereo `Float32` `CMSampleBuffer` at `presentationTimeStamp`.
    public static func makeStereo48kSampleBuffer(
        interleavedStereo: [Float],
        presentationTimeStamp: CMTime
    ) -> CMSampleBuffer? {
        let frameCount = interleavedStereo.count / 2
        guard frameCount > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return nil
        }

        let byteLen = frameCount * 8
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        let copied: Bool = interleavedStereo.withUnsafeBytes { rawBytes in
            guard let base = rawBytes.baseAddress else { return false }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteLen
            ) == kCMBlockBufferNoErr
        }
        guard copied else { return nil }

        var sampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: presentationTimeStamp,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }
}

public enum AnimatedGIFEncoder {
    public struct Frame: Sendable {
        public let image: CGImage
        public let delaySeconds: Double

        public init(image: CGImage, delaySeconds: Double) {
            self.image = image
            self.delaySeconds = max(0.02, delaySeconds)
        }
    }

    public static func encodeFrames(
        _ frames: [Frame],
        to destinationURL: URL,
        loopCount: Int = 0
    ) throws {
        guard !frames.isEmpty else {
            throw ScreenRecordingError.noFramesCaptured
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var expandedFrames: [(image: CGImage, delay: Double)] = []
        expandedFrames.reserveCapacity(frames.count)
        for frame in frames {
            var remaining = max(0.02, min(60.0, frame.delaySeconds.isFinite ? frame.delaySeconds : 0.05))
            while remaining > 5.0 {
                expandedFrames.append((frame.image, 5.0))
                remaining -= 5.0
            }
            if remaining >= 0.02 || expandedFrames.isEmpty {
                expandedFrames.append((frame.image, max(0.02, remaining)))
            }
        }

        guard let dest = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            UTType.gif.identifier as CFString,
            expandedFrames.count,
            nil
        ) else {
            throw ScreenRecordingError.gifConversionFailed("CGImageDestinationCreateWithURL failed")
        }

        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: loopCount
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)

        for item in expandedFrames {
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: item.delay,
                    kCGImagePropertyGIFUnclampedDelayTime: item.delay
                ]
            ]
            CGImageDestinationAddImage(dest, item.image, frameProps as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw ScreenRecordingError.gifConversionFailed("CGImageDestinationFinalize failed")
        }
    }

    /// Converts an MP4 video file into a crisp, compact looping GIF using `AVAssetReader` + `ImageIO`,
    /// downscaling Retina frames cleanly to `<= maxLongEdge` and sampling at `targetFPS`.
    public static func convertMP4ToGIF(
        mp4URL: URL,
        to gifURL: URL,
        backingScale: Double = 2.0,
        maxLongEdge: Int = 1280,
        targetFPS: Double = 14.0,
        maxFrames: Int = 450
    ) async throws {
        let asset = AVURLAsset(url: mp4URL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw ScreenRecordingError.gifConversionFailed("Missing video track")
        }
        let durationTime = (try? await asset.load(.duration)) ?? .zero
        let durationSec = max(0.05, CMTimeGetSeconds(durationTime).isFinite ? CMTimeGetSeconds(durationTime) : 1.0)
        let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? CGSize(width: 640, height: 480)

        // Downscale 2x Retina capture to 1x logical point size (capped at maxLongEdge) so GIF files stay crisp & compact
        let effectiveScale = max(1.0, backingScale)
        var targetW = max(16.0, Double(naturalSize.width) / effectiveScale)
        var targetH = max(16.0, Double(naturalSize.height) / effectiveScale)
        let longest = max(targetW, targetH)
        if longest > Double(maxLongEdge) {
            let r = Double(maxLongEdge) / longest
            targetW *= r
            targetH *= r
        }
        let outW = max(2, Int(targetW.rounded()))
        let outH = max(2, Int(targetH.rounded()))

        // Adapt sampling interval so long recordings never exceed `maxFrames`
        let effectiveFPS = min(targetFPS, max(2.0, Double(maxFrames) / durationSec))
        let minStepSec = 1.0 / effectiveFPS

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw ScreenRecordingError.gifConversionFailed("Cannot attach video reader output")
        }
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw ScreenRecordingError.gifConversionFailed(reader.error?.localizedDescription ?? "AVAssetReader failed")
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var sampled: [(image: CGImage, pts: Double)] = []
        var nextTargetPTS: Double = 0.0

        while reader.status == .reading, let sb = trackOutput.copyNextSampleBuffer() {
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            let safePTS = pts.isFinite ? max(0.0, pts) : (sampled.last.map { $0.pts + minStepSec } ?? 0.0)
            if !sampled.isEmpty && safePTS + 0.004 < nextTargetPTS {
                continue
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sb),
                  let cgImg = Self.makeDownscaledCGImage(
                      from: pixelBuffer,
                      targetWidth: outW,
                      targetHeight: outH,
                      colorSpace: colorSpace
                  ) else {
                continue
            }
            sampled.append((image: cgImg, pts: safePTS))
            nextTargetPTS = safePTS + minStepSec
            if sampled.count >= maxFrames {
                reader.cancelReading()
                break
            }
        }

        guard !sampled.isEmpty else {
            throw ScreenRecordingError.noFramesCaptured
        }

        var frames: [Frame] = []
        frames.reserveCapacity(sampled.count)
        for i in 0..<sampled.count {
            let delay: Double
            if i + 1 < sampled.count {
                delay = max(0.03, sampled[i + 1].pts - sampled[i].pts)
            } else {
                delay = max(0.05, min(30.0, max(minStepSec, durationSec - sampled[i].pts)))
            }
            frames.append(Frame(image: sampled[i].image, delaySeconds: delay))
        }

        try encodeFrames(frames, to: gifURL, loopCount: 0)
    }

    private static func makeDownscaledCGImage(
        from pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return nil }

        let bgraInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: baseAddr,
            size: bytesPerRow * srcH,
            releaseData: { _, _, _ in }
        ),
        let srcCG = CGImage(
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bgraInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        guard let dstCtx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        dstCtx.interpolationQuality = .high
        dstCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return dstCtx.makeImage()
    }
}
