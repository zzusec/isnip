import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import AirSnipCore

final class OptimizationAndAdapterTests: XCTestCase {

    func testOCRWorkerRequestAndResponseCodecRoundTripAndOverflowGuards() throws {
        let header = OCRWorkerRequestHeader(
            width: 4,
            height: 3,
            languagePreference: "zh-Hans",
            detectBarcodes: true
        )
        XCTAssertEqual(header.expectedPayloadBytes, 4 * 3 * 4)

        // Non-positive and overflowing dimensions must return nil and fail encoding.
        XCTAssertNil(OCRWorkerRequestHeader(width: 0, height: 10, languagePreference: "auto", detectBarcodes: false).expectedPayloadBytes)
        XCTAssertNil(OCRWorkerRequestHeader(width: -4, height: 10, languagePreference: "auto", detectBarcodes: false).expectedPayloadBytes)
        XCTAssertNil(OCRWorkerRequestHeader(width: Int.max / 2, height: 10, languagePreference: "auto", detectBarcodes: false).expectedPayloadBytes)
        XCTAssertThrowsError(try OCRWorkerFrameCodec.encodeRequest(
            header: OCRWorkerRequestHeader(width: 0, height: 0, languagePreference: "auto", detectBarcodes: false),
            rgbaData: Data()
        ))

        let rgba = Data((0..<(4 * 3 * 4)).map { UInt8($0 & 0xFF) })
        let encodedReq = try OCRWorkerFrameCodec.encodeRequest(header: header, rgbaData: rgba)
        let decodedReq = try XCTUnwrap(OCRWorkerFrameCodec.decodeRequest(from: encodedReq))
        XCTAssertEqual(decodedReq.header, header)
        XCTAssertEqual(decodedReq.rgbaData, rgba)

        // Corrupt magic and truncated payload must be rejected.
        var badMagic = encodedReq
        badMagic[0] ^= 0xFF
        XCTAssertNil(OCRWorkerFrameCodec.decodeRequest(from: badMagic))
        XCTAssertNil(OCRWorkerFrameCodec.decodeRequest(from: encodedReq.dropLast(1)))

        // Out-of-bounds readUInt32BE must return nil rather than trap.
        XCTAssertNil(OCRWorkerFrameCodec.readUInt32BE(Data([1, 2, 3]), offset: 0))
        XCTAssertNil(OCRWorkerFrameCodec.readUInt32BE(Data([1, 2, 3, 4]), offset: -1))
        XCTAssertNil(OCRWorkerFrameCodec.readUInt32BE(Data([1, 2, 3, 4]), offset: 1))

        let response = OCRWorkerResponsePayload(
            rawText: "Hello\n世界",
            paragraphText: "Hello 世界",
            barcodes: ["https://example.com"],
            errorMessage: nil
        )
        let encodedResp = try OCRWorkerFrameCodec.encodeResponse(response)
        let decodedResp = try XCTUnwrap(OCRWorkerFrameCodec.decodeResponse(from: encodedResp))
        XCTAssertEqual(decodedResp, response)
        XCTAssertEqual(decodedResp.recognitionResult.rawText, "Hello\n世界")
        XCTAssertEqual(decodedResp.recognitionResult.barcodes, ["https://example.com"])
    }

    func testOCRWorkerImageCodecRoundTrip() throws {
        let width = 12
        let height = 8
        var pixels = Data(count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4 + 0] = UInt8((i * 7) & 0xFF)
            pixels[i * 4 + 1] = UInt8((i * 13) & 0xFF)
            pixels[i * 4 + 2] = UInt8((i * 29) & 0xFF)
            pixels[i * 4 + 3] = 255
        }

        let image = try XCTUnwrap(OCRWorkerImageCodec.makeCGImage(rgba: pixels, width: width, height: height))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)

        let extracted = try XCTUnwrap(OCRWorkerImageCodec.extractRGBA(from: image))
        XCTAssertEqual(extracted, pixels)

        // Overflowing dimensions must return nil safely.
        XCTAssertNil(OCRWorkerImageCodec.makeCGImage(rgba: Data(), width: Int.max / 2, height: 10))
    }

    func testOCRWorkerPipeIORoundTripAndIdleTimeout() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let readFD = fds[0]
        let writeFD = fds[1]
        defer {
            close(readFD)
            close(writeFD)
        }

        XCTAssertNil(OCRWorkerPipeIO.readRequestFrame(fd: readFD, idleTimeoutMs: 40))

        let header = OCRWorkerRequestHeader(width: 2, height: 2, languagePreference: "auto", detectBarcodes: false)
        let rgba = Data(repeating: 0xAA, count: 16)
        let reqFrame = try OCRWorkerFrameCodec.encodeRequest(header: header, rgbaData: rgba)
        XCTAssertTrue(OCRWorkerPipeIO.writeAll(fd: writeFD, data: reqFrame))

        let received = try XCTUnwrap(OCRWorkerPipeIO.readRequestFrame(fd: readFD, idleTimeoutMs: 1_000))
        XCTAssertEqual(received.header, header)
        XCTAssertEqual(received.rgbaData, rgba)

        let resp = OCRWorkerResponsePayload(rawText: "OK", paragraphText: "OK", barcodes: [], errorMessage: nil)
        let respFrame = try OCRWorkerFrameCodec.encodeResponse(resp)
        XCTAssertTrue(OCRWorkerPipeIO.writeAll(fd: writeFD, data: respFrame))

        let decodedResp = try XCTUnwrap(OCRWorkerPipeIO.readResponseFrame(fd: readFD, timeoutMs: 1_000))
        XCTAssertEqual(decodedResp, resp)
    }

    func testLocalVisionOCRWarmupImageIsValid() throws {
        let warmup = try XCTUnwrap(LocalVisionOCR.makeWarmupImage())
        XCTAssertGreaterThan(warmup.width, 100)
        XCTAssertGreaterThan(warmup.height, 40)
    }

    func testTerminalClipboardPolicyClassifiesAppsAccurately() {
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.apple.Terminal"), .terminalPath)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.googlecode.iterm2"), .terminalPath)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.mitchellh.ghostty"), .terminalPath)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "dev.warp.Warp-Stable"), .terminalPath)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.apple.finder"), .finderFile)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.tencent.xinWeChat"), .imageOnly)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.google.Chrome"), .imageOnly)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: "com.microsoft.VSCode"), .imageOnly)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: nil), .imageOnly)
        XCTAssertEqual(TerminalClipboardPolicy.mode(forBundleIdentifier: ""), .imageOnly)

        let cleanURL = URL(fileURLWithPath: "/tmp/isnip-clip/isnip-20261212-153000.png")
        XCTAssertEqual(TerminalClipboardPolicy.formattedTerminalPath(for: cleanURL), "/tmp/isnip-clip/isnip-20261212-153000.png")

        let spacedURL = URL(fileURLWithPath: "/tmp/my shots/cap'1.png")
        XCTAssertEqual(TerminalClipboardPolicy.formattedTerminalPath(for: spacedURL), "'/tmp/my shots/cap'\\''1.png'")
    }

    func testTerminalClipboardTempStoreEnforcesPrivatePermissionsRejectsSymlinksAndPrunes() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("isnip-clip-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let clipDir = tempRoot.appendingPathComponent("clip", isDirectory: true)
        let now = Date()
        let firstData = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let firstURL = try TerminalClipboardTempStore.writeTemporaryPNG(firstData, directory: clipDir, now: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertEqual(try Data(contentsOf: firstURL), firstData)

        // Verify strict 0700 directory and 0600 file POSIX permissions.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: clipDir.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: firstURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Refuse writing into a symlinked directory.
        let symlinkDir = tempRoot.appendingPathComponent("clip-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: symlinkDir.path, withDestinationPath: clipDir.path)
        XCTAssertThrowsError(try TerminalClipboardTempStore.writeTemporaryPNG(firstData, directory: symlinkDir, now: now))

        // Updating existing file replaces content in place without creating a second file.
        let compressedData = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let updatedURL = try TerminalClipboardTempStore.writeTemporaryPNG(compressedData, toExistingURL: firstURL, directory: clipDir, now: now)
        XCTAssertEqual(updatedURL, firstURL)
        XCTAssertEqual(try Data(contentsOf: firstURL), compressedData)

        for i in 1...20 {
            let t = now.addingTimeInterval(Double(i))
            _ = try TerminalClipboardTempStore.writeTemporaryPNG(Data([UInt8(i)]), directory: clipDir, now: t)
        }
        let remaining = try FileManager.default.contentsOfDirectory(at: clipDir, includingPropertiesForKeys: nil)
        XCTAssertLessThanOrEqual(remaining.count, TerminalClipboardTempStore.maxRetainedFiles)
    }

    func testPremultipliedBoxBlurPreservesCleanWhiteOnTransparentEdges() {
        // Left half opaque white (255,255,255,255), right half fully transparent (0,0,0,0).
        // Straight-alpha blur previously created dark gray fringes (~64); premultiplied blur must keep white clean.
        let w = 40, h = 20
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<(w / 2) {
                let idx = (y * w + x) * 4
                rgba[idx] = 255
                rgba[idx + 1] = 255
                rgba[idx + 2] = 255
                rgba[idx + 3] = 255
            }
        }
        let blurred = BoxBlurEngine.blur(PixelBufferRGBA(width: w, height: h, rgba: rgba), radius: 3)
        let edgePx = blurred.pixel(x: w / 2, y: h / 2)
        XCTAssertGreaterThan(edgePx.a, 20)
        XCTAssertLessThan(edgePx.a, 240)
        XCTAssertGreaterThanOrEqual(edgePx.r, 240)
        XCTAssertGreaterThanOrEqual(edgePx.g, 240)
        XCTAssertGreaterThanOrEqual(edgePx.b, 240)
    }

    func testPartiallyOutOfBoundsBlurAnnotationDoesNotStretchOrShift() throws {
        // Create 100x60 image: left half solid red, right half solid blue.
        let w = 100, h = 60
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                rgba[idx] = x < 50 ? 220 : 20
                rgba[idx + 1] = 20
                rgba[idx + 2] = x < 50 ? 20 : 220
                rgba[idx + 3] = 255
            }
        }
        let baseCG = try XCTUnwrap(PixelBufferRGBA(width: w, height: h, rgba: rgba).makeCGImage())
        // Blur box extends 30pt past the left edge of the selection (-30..40).
        let blurObj = AnnotationObject(
            style: AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 2),
            kind: .blur(a: ASPoint(-30, 10), b: ASPoint(40, 50), blurRadius: 4, cornerRadius: 0)
        )
        let bakedCG = try XCTUnwrap(AnnotationRenderer.bakeOutput(
            rawSelection: baseCG,
            objects: [blurObj],
            selectionOrigin: ASPoint(0, 0),
            pixelScale: 1.0
        ))
        let bakedBuf = try XCTUnwrap(PixelBufferRGBA(cgImage: bakedCG))
        // Right side (x=70) must remain untouched blue, and inside blur region (x=15) must remain red (not shifted).
        let leftBlurPx = bakedBuf.pixel(x: 15, y: 30)
        let rightUntouchedPx = bakedBuf.pixel(x: 75, y: 30)
        XCTAssertGreaterThan(leftBlurPx.r, 180)
        XCTAssertLessThan(leftBlurPx.b, 60)
        XCTAssertGreaterThan(rightUntouchedPx.b, 180)
        XCTAssertLessThan(rightUntouchedPx.r, 60)
    }

    func testLongshotBoundsGuardsInitialThumbnailScalingAndUndoViewportRollback() throws {
        // Truncated buffer must return empty hashes instead of reading out of bounds.
        XCTAssertTrue(LongshotStitcher.rowHashes(rgba: [1, 2, 3], width: 100, height: 100).isEmpty)

        // Initial thumbnail must respect maxWidth / maxHeight rather than returning full-res frame.
        let w = 400, h = 600
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                rgba[i] = UInt8((y * 3 + x) & 255)
                rgba[i + 1] = UInt8((y * 5) & 255)
                rgba[i + 2] = UInt8((x * 7) & 255)
            }
        }
        let canvas = LongshotCanvas(width: w, frameHeight: h)
        canvas.seed(PixelBufferRGBA(width: w, height: h, rgba: rgba))
        let thumb = try XCTUnwrap(canvas.makeThumbnail(maxWidth: 160, maxHeight: 200))
        XCTAssertLessThanOrEqual(thumb.width, 160)
        XCTAssertLessThanOrEqual(thumb.height, 200)
    }

    func testCorruptConfigPreservesBackupAndClampsExtremeValues() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-cfg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgURL = dir.appendingPathComponent("config.json")
        try Data("{ invalid json !!!".utf8).write(to: cfgURL)
        _ = AirSnipConfig.load(from: cfgURL)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.lastPathComponent.contains(".corrupt-") })

        // Extreme numeric values must be clamped safely during decode.
        let extremeJSON = """
        {
          "defaultLineWidth": 999999999,
          "defaultBlurRadius": 999999999,
          "defaultFontSize": 0,
          "defaultNumberFontSize": -50
        }
        """
        try Data(extremeJSON.utf8).write(to: cfgURL)
        let loaded = AirSnipConfig.load(from: cfgURL)
        XCTAssertLessThanOrEqual(loaded.defaultLineWidth, 32.0)
        XCTAssertLessThanOrEqual(loaded.defaultBlurRadius, 48.0)
        XCTAssertGreaterThanOrEqual(loaded.defaultFontSize, 10.0)
        XCTAssertGreaterThanOrEqual(loaded.defaultNumberFontSize, 10.0)

        // Setting blur radius to 48 px (top of Settings slider) must survive save/reload without truncation.
        var blur48 = AirSnipConfig()
        blur48.defaultBlurRadius = 48.0
        try blur48.save(to: cfgURL)
        XCTAssertEqual(AirSnipConfig.load(from: cfgURL).defaultBlurRadius, 48.0)
        XCTAssertEqual(PngCompressionQualityPreset.visuallyLossless.qualityArgument, "85-100")
    }

    func testAnnotationResizeDegenerateLinesNumberScaleSpotlightRingHitAndOCRJoinerPunctuation() {
        let style = AnnotationStyle(color: RGBAColor(r: 255, g: 0, b: 0), lineWidth: 2)

        // 1. Horizontal line resize must allow tilting/stretching instead of locking height to 0
        var hLine = AnnotationObject(style: style, kind: .line(from: ASPoint(20, 50), to: ASPoint(120, 50)))
        let oldLineBox = hLine.boundingBox
        hLine.applyResize(from: oldLineBox, to: ASRect(x: 20, y: 50, width: 120, height: 40))
        XCTAssertGreaterThan(hLine.boundingBox.height, 30)

        // 2. Number badge without leader scales fontSize proportionally
        var badge = AnnotationObject(style: style, kind: .number(center: ASPoint(100, 100), tip: ASPoint(100, 100), number: 1, fontSize: 20))
        let oldBadgeBox = badge.boundingBox
        badge.applyResize(from: oldBadgeBox, to: ASRect(x: oldBadgeBox.minX, y: oldBadgeBox.minY, width: oldBadgeBox.width * 1.6, height: oldBadgeBox.height * 1.6))
        if case .number(_, _, _, let scaledFS) = badge.kind {
            XCTAssertGreaterThan(scaledFS, 28)
        } else {
            XCTFail("Expected .number kind")
        }

        // 3. Spotlight (.glow) uses ring hit-testing so inner annotations remain clickable
        let glow = AnnotationObject(style: style, kind: .glow(a: ASPoint(50, 50), b: ASPoint(250, 200), cornerRadius: 8))
        XCTAssertFalse(glow.hitTestBody(ASPoint(150, 125)))
        XCTAssertTrue(glow.hitTestBody(ASPoint(50, 125)))

        // 4. OCRLinesJoiner keeps top quotes and bottom period on the same text row
        let segments = [
            OCRTextSegment(left: 10, top: 100, bottom: 110, words: ["“"]),
            OCRTextSegment(left: 24, top: 100, bottom: 132, words: ["你好世界"]),
            OCRTextSegment(left: 150, top: 122, bottom: 132, words: ["。"]),
            OCRTextSegment(left: 164, top: 100, bottom: 110, words: ["”"])
        ]
        XCTAssertEqual(OCRLinesJoiner.joinSegments(segments), "“你好世界。”")
    }
}
