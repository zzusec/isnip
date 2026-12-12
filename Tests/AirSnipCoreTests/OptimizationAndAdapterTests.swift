import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import AirSnipCore

final class OptimizationAndAdapterTests: XCTestCase {

    func testOCRWorkerRequestAndResponseCodecRoundTrip() throws {
        let header = OCRWorkerRequestHeader(
            width: 4,
            height: 3,
            languagePreference: "zh-Hans",
            detectBarcodes: true
        )
        XCTAssertEqual(header.expectedPayloadBytes, 4 * 3 * 4)

        let rgba = Data((0..<header.expectedPayloadBytes).map { UInt8($0 & 0xFF) })
        let encodedReq = try OCRWorkerFrameCodec.encodeRequest(header: header, rgbaData: rgba)
        let decodedReq = try XCTUnwrap(OCRWorkerFrameCodec.decodeRequest(from: encodedReq))
        XCTAssertEqual(decodedReq.header, header)
        XCTAssertEqual(decodedReq.rgbaData, rgba)

        // Corrupt magic must be rejected cleanly.
        var badMagic = encodedReq
        badMagic[0] ^= 0xFF
        XCTAssertNil(OCRWorkerFrameCodec.decodeRequest(from: badMagic))

        // Truncated payload must be rejected.
        XCTAssertNil(OCRWorkerFrameCodec.decodeRequest(from: encodedReq.dropLast(1)))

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

        // Empty pipe times out promptly instead of blocking indefinitely.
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

    func testTerminalClipboardTempStoreWritesUpdatesAndPrunes() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("isnip-clip-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let now = Date()
        let firstData = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let firstURL = try TerminalClipboardTempStore.writeTemporaryPNG(firstData, directory: tempRoot, now: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertEqual(try Data(contentsOf: firstURL), firstData)

        // Updating existing file replaces content in place without creating a second file.
        let compressedData = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let updatedURL = try TerminalClipboardTempStore.writeTemporaryPNG(compressedData, toExistingURL: firstURL, directory: tempRoot, now: now)
        XCTAssertEqual(updatedURL, firstURL)
        XCTAssertEqual(try Data(contentsOf: firstURL), compressedData)

        // Create 20 more files and verify retention cap keeps at most 16.
        for i in 1...20 {
            let t = now.addingTimeInterval(Double(i))
            _ = try TerminalClipboardTempStore.writeTemporaryPNG(Data([UInt8(i)]), directory: tempRoot, now: t)
        }
        let remaining = try FileManager.default.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil)
        XCTAssertLessThanOrEqual(remaining.count, TerminalClipboardTempStore.maxRetainedFiles)
    }
}
