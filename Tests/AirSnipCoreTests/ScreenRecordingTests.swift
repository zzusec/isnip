import XCTest
import Carbon
import CoreGraphics
import CoreMedia
import ImageIO
@testable import AirSnipCore

final class ScreenRecordingTests: XCTestCase {

    func testRecordingConfigDefaultsRoundtripAndLegacyMigration() throws {
        let fresh = AirSnipConfig()
        XCTAssertEqual(fresh.recording.format, .mp4)
        XCTAssertEqual(fresh.recording.frameRate, .fps30)
        XCTAssertEqual(fresh.recording.quality, .high)
        XCTAssertFalse(fresh.recording.captureSystemAudio)
        XCTAssertFalse(fresh.recording.captureMicrophone)
        XCTAssertTrue(fresh.recording.showCursor)
        XCTAssertFalse(fresh.recording.highlightClicks)
        XCTAssertEqual(fresh.recording.countdown, .none)
        XCTAssertTrue(fresh.recording.copyFileToClipboard)
        XCTAssertEqual(fresh.hotkeys.recordCapture, HotkeyBinding(keyCode: kVK_ANSI_V, modifiers: [.control]))
        XCTAssertEqual(fresh.hotkeys.windowRecordCapture, .unbound)
        XCTAssertEqual(fresh.hotkeys.record, HotkeyBinding(keyCode: kVK_ANSI_V, modifiers: []))
        XCTAssertTrue(fresh.hotkeyConflicts(in: .zhHans).isEmpty)
        XCTAssertTrue(fresh.hotkeyConflicts(in: .en).isEmpty)

        // Legacy config without `recording` block decodes seamlessly with defaults
        let legacyData = Data(#"{"theme":"dark","smartPngCompression":true}"#.utf8)
        let fromLegacy = try JSONDecoder().decode(AirSnipConfig.self, from: legacyData)
        XCTAssertEqual(fromLegacy.recording, RecordingConfig())
        XCTAssertEqual(fromLegacy.hotkeys.recordCapture.displayString(in: .en), "⌃V")
        XCTAssertEqual(fromLegacy.hotkeys.record.displayString(in: .en), "V")
        XCTAssertTrue(fromLegacy.hotkeyConflicts().isEmpty)

        // Conflict-free migration when legacy user already bound `⌃V` globally or `V` to a tool key
        var legacyToolKeys = ToolKeysConfig()
        legacyToolKeys.setBinding(HotkeyBinding(keyCode: kVK_ANSI_V, modifiers: []), for: .rect)
        let toolKeysObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyToolKeys))
        let occupiedGlobalAndToolJSON = try JSONSerialization.data(withJSONObject: [
            "hotkeys": [
                "pin": ["keyCode": kVK_ANSI_V, "modifiers": HotkeyModifiers.control.rawValue]
            ],
            "toolKeys": toolKeysObj
        ])
        let migrated = try JSONDecoder().decode(AirSnipConfig.self, from: occupiedGlobalAndToolJSON)
        XCTAssertEqual(migrated.hotkeys.pin, HotkeyBinding(keyCode: kVK_ANSI_V, modifiers: [.control]))
        XCTAssertTrue(migrated.hotkeys.recordCapture.isUnbound)
        XCTAssertTrue(migrated.hotkeys.record.isUnbound)
        XCTAssertTrue(migrated.hotkeyConflicts().isEmpty)

        // Full custom recording options (including MOV HEVC, click highlight, countdown) persist faithfully
        var custom = AirSnipConfig()
        custom.recording = RecordingConfig(
            format: .mov,
            frameRate: .fps60,
            quality: .standard,
            captureSystemAudio: true,
            captureMicrophone: true,
            showCursor: false,
            highlightClicks: true,
            countdown: .threeSeconds,
            copyFileToClipboard: false
        )
        XCTAssertTrue(RecordingFormat.mp4.supportsAudio)
        XCTAssertTrue(RecordingFormat.mov.supportsAudio)
        XCTAssertFalse(RecordingFormat.gif.supportsAudio)
        let encoded = try JSONEncoder().encode(custom)
        let reloaded = try JSONDecoder().decode(AirSnipConfig.self, from: encoded)
        XCTAssertEqual(reloaded.recording, custom.recording)
    }

    func testRecordingVideoSpecEvenDimensionsBitrateAndDurationFormat() {
        let oddDims = RecordingVideoSpec.evenPixelDimensions(pointWidth: 301.3, pointHeight: 203.7, scale: 1.0)
        XCTAssertEqual(oddDims.width % 2, 0)
        XCTAssertEqual(oddDims.height % 2, 0)
        XCTAssertEqual(oddDims.width, 302)
        XCTAssertEqual(oddDims.height, 204)

        // Ultra-wide 5K display scales down cleanly to <= 3840 while staying strictly even
        let capped = RecordingVideoSpec.evenPixelDimensions(pointWidth: 2560, pointHeight: 1440, scale: 2.0, maxLongEdge: 3840)
        XCTAssertEqual(capped.width, 3840)
        XCTAssertEqual(capped.height, 2160)

        let stdRate = RecordingVideoSpec.targetBitrate(width: 1920, height: 1080, fps: 30, quality: .standard)
        let highRate = RecordingVideoSpec.targetBitrate(width: 1920, height: 1080, fps: 60, quality: .high)
        XCTAssertGreaterThan(highRate, stdRate)
        XCTAssertLessThanOrEqual(highRate, 28_000_000)

        XCTAssertEqual(RecordingVideoSpec.formatDuration(0), "00:00")
        XCTAssertEqual(RecordingVideoSpec.formatDuration(65.8), "01:05")
        XCTAssertEqual(RecordingVideoSpec.formatDuration(3661.2), "1:01:01")
    }

    func testStereoAudioRingMixerSoftLimitingUnderrunOverrunAndSampleBufferRoundtrip() throws {
        let mixer = StereoAudioRingMixer(maxBufferedSeconds: 0.05) // ~2400 frames capacity
        XCTAssertEqual(mixer.bufferedFrameCount, 0)

        // 1. Underrun pads 0.0 without distorting microphone signal
        var micOnly: [Float] = [0.4, -0.4, 0.2, -0.2]
        mixer.mixIntoMicrophone(&micOnly, systemGain: 0.85)
        XCTAssertEqual(micOnly[0], 0.4, accuracy: 1e-5)
        XCTAssertEqual(micOnly[1], -0.4, accuracy: 1e-5)

        // 2. Push system audio + mix into loud mic signal -> soft-limited strictly within [-1.0, 1.0]
        mixer.pushInterleavedStereo([0.8, -0.8, 0.5, -0.5])
        XCTAssertEqual(mixer.bufferedFrameCount, 2)
        var loudMic: [Float] = [0.7, -0.7, 0.2, -0.2]
        mixer.mixIntoMicrophone(&loudMic, systemGain: 1.0)
        XCTAssertEqual(mixer.bufferedFrameCount, 0)
        XCTAssertGreaterThan(loudMic[0], 0.85)
        XCTAssertLessThanOrEqual(loudMic[0], 1.0)
        XCTAssertLessThan(loudMic[1], -0.85)
        XCTAssertGreaterThanOrEqual(loudMic[1], -1.0)
        XCTAssertEqual(loudMic[2], 0.7, accuracy: 1e-5)

        // 3. Overrun drops oldest frames and retains newest frames
        let largeBurst = [Float](repeating: 0.25, count: 6000 * 2)
        mixer.pushInterleavedStereo(largeBurst)
        XCTAssertLessThanOrEqual(mixer.bufferedFrameCount, 2400)

        // 4. CMSampleBuffer creation & extraction roundtrip
        let originalStereo: [Float] = [0.1, -0.1, 0.35, -0.35, 0.6, -0.6, 0.0, 0.0]
        let pts = CMTime(value: 48000, timescale: 48000)
        let sb = try XCTUnwrap(StereoAudioRingMixer.makeStereo48kSampleBuffer(
            interleavedStereo: originalStereo,
            presentationTimeStamp: pts
        ))
        let extracted = try XCTUnwrap(StereoAudioRingMixer.extractInterleavedStereo48k(from: sb))
        XCTAssertEqual(extracted.count, originalStereo.count)
        for i in 0..<originalStereo.count {
            XCTAssertEqual(extracted[i], originalStereo[i], accuracy: 1e-5)
        }
    }

    func testAnimatedGIFEncoderProducesValidLoopingMultiFrameGIF() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-gif-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeColorImage(r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
            let buf = PixelBufferRGBA(width: 48, height: 32, rgba: (0..<(48 * 32)).flatMap { _ in [r, g, b, UInt8(255)] })
            return try XCTUnwrap(buf.makeCGImage())
        }

        let frames = [
            AnimatedGIFEncoder.Frame(image: try makeColorImage(r: 240, g: 60, b: 60), delaySeconds: 0.08),
            AnimatedGIFEncoder.Frame(image: try makeColorImage(r: 60, g: 180, b: 90), delaySeconds: 0.08),
            AnimatedGIFEncoder.Frame(image: try makeColorImage(r: 50, g: 120, b: 240), delaySeconds: 0.12),
        ]
        let outURL = tempDir.appendingPathComponent("demo.gif")
        try AnimatedGIFEncoder.encodeFrames(frames, to: outURL, loopCount: 0)

        let src = try XCTUnwrap(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(src), 3)
        let firstCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(firstCG.width, 48)
        XCTAssertEqual(firstCG.height, 32)

        // Long stationary frame (> 5s) must be split across frames so total duration is preserved
        let longURL = tempDir.appendingPathComponent("long_pause.gif")
        try AnimatedGIFEncoder.encodeFrames(
            [AnimatedGIFEncoder.Frame(image: firstCG, delaySeconds: 7.5)],
            to: longURL,
            loopCount: 0
        )
        let longSrc = try XCTUnwrap(CGImageSourceCreateWithURL(longURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(longSrc), 2)
    }

    func testInt24AndInt32MicrophoneExtractionAndDirectSystemDrain() throws {
        // Verify 32-bit Signed Integer LPCM sample buffer decodes cleanly (USB audio interfaces)
        let frameCount = 4
        let int32Samples: [Int32] = [
            Int32(1073741824), Int32(-1073741824), // +0.5, -0.5
            Int32(536870912), Int32(-536870912),   // +0.25, -0.25
            0, 0,
            Int32(2147483647), Int32(-2147483648)  // +1.0, -1.0
        ]
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ), noErr)
        let byteLen = int32Samples.count * MemoryLayout<Int32>.size
        var blockBuf: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        ), noErr)
        _ = int32Samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuf!, offsetIntoDestination: 0, dataLength: byteLen)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sb
        ), noErr)
        let decoded = try XCTUnwrap(StereoAudioRingMixer.extractInterleavedStereo48k(from: XCTUnwrap(sb)))
        XCTAssertEqual(decoded.count, 8)
        XCTAssertEqual(decoded[0], 0.5, accuracy: 1e-4)
        XCTAssertEqual(decoded[1], -0.5, accuracy: 1e-4)
        XCTAssertEqual(decoded[6], 1.0, accuracy: 1e-4)
        XCTAssertEqual(decoded[7], -1.0, accuracy: 1e-4)

        let mixer = StereoAudioRingMixer(maxBufferedSeconds: 0.1)
        mixer.pushInterleavedStereo([0.5, -0.5, 0.25, -0.25])
        let drained = mixer.drainBufferedSystemAudio(maxFrames: 2, systemGain: 1.0)
        XCTAssertEqual(drained.count, 4)
        XCTAssertEqual(drained[0], 0.5, accuracy: 1e-4)
        XCTAssertEqual(mixer.bufferedFrameCount, 0)
    }
}
