import CoreGraphics
import Darwin
import Foundation

public struct OCRWorkerRequestHeader: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let languagePreference: String
    public let detectBarcodes: Bool
    public let appLanguage: AppLanguage?

    public init(
        width: Int,
        height: Int,
        languagePreference: String,
        detectBarcodes: Bool,
        appLanguage: AppLanguage? = nil
    ) {
        self.width = width
        self.height = height
        self.languagePreference = languagePreference
        self.detectBarcodes = detectBarcodes
        self.appLanguage = appLanguage
    }

    /// Returns `nil` when dimensions are non-positive or byte count overflows `Int`.
    public var expectedPayloadBytes: Int? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, overflow1) = width.multipliedReportingOverflow(by: height)
        if overflow1 { return nil }
        let (bytes, overflow2) = pixels.multipliedReportingOverflow(by: 4)
        return overflow2 || bytes <= 0 ? nil : bytes
    }
}

public struct OCRWorkerResponsePayload: Codable, Equatable, Sendable {
    public let rawText: String
    public let paragraphText: String
    public let barcodes: [String]
    public let errorMessage: String?

    public init(
        rawText: String = "",
        paragraphText: String = "",
        barcodes: [String] = [],
        errorMessage: String? = nil
    ) {
        self.rawText = rawText
        self.paragraphText = paragraphText
        self.barcodes = barcodes
        self.errorMessage = errorMessage
    }

    public init(result: OCRRecognitionResult) {
        self.rawText = result.rawText
        self.paragraphText = result.paragraphText
        self.barcodes = result.barcodes
        self.errorMessage = nil
    }

    public var recognitionResult: OCRRecognitionResult {
        OCRRecognitionResult(rawText: rawText, paragraphText: paragraphText, barcodes: barcodes)
    }
}

public enum OCRWorkerFrameCodec {
    public static let requestMagic: UInt32 = 0x4953_4F57  // 'ISOW'
    public static let responseMagic: UInt32 = 0x4953_4F52 // 'ISOR'
    public static let maxHeaderBytes: Int = 64 * 1024
    public static let maxPayloadBytes: Int = 256 * 1024 * 1024
    public static let maxResponseBytes: Int = 16 * 1024 * 1024

    public static func encodeRequestPrefix(header: OCRWorkerRequestHeader, payloadByteCount: Int) throws -> Data {
        let headerJSON = try JSONEncoder().encode(header)
        guard let expectedBytes = header.expectedPayloadBytes,
              expectedBytes > 0,
              headerJSON.count <= maxHeaderBytes,
              payloadByteCount == expectedBytes,
              payloadByteCount <= maxPayloadBytes else {
            throw NSError(domain: "iSnip.OCRWorker", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Invalid OCR worker request dimensions or payload size"
            ])
        }
        var out = Data()
        out.reserveCapacity(12 + headerJSON.count)
        appendUInt32BE(requestMagic, to: &out)
        appendUInt32BE(UInt32(headerJSON.count), to: &out)
        out.append(headerJSON)
        appendUInt32BE(UInt32(payloadByteCount), to: &out)
        return out
    }

    public static func encodeRequest(header: OCRWorkerRequestHeader, rgbaData: Data) throws -> Data {
        var out = try encodeRequestPrefix(header: header, payloadByteCount: rgbaData.count)
        out.append(rgbaData)
        return out
    }

    public static func decodeRequest(from data: Data) -> (header: OCRWorkerRequestHeader, rgbaData: Data)? {
        guard data.count >= 12,
              readUInt32BE(data, offset: 0) == requestMagic,
              let rawHeaderLen = readUInt32BE(data, offset: 4) else {
            return nil
        }
        let headerLen = Int(rawHeaderLen)
        guard headerLen > 0, headerLen <= maxHeaderBytes, data.count >= 12 + headerLen else { return nil }
        let headerSlice = data.subdata(in: 8..<(8 + headerLen))
        guard let header = try? JSONDecoder().decode(OCRWorkerRequestHeader.self, from: headerSlice),
              let expectedBytes = header.expectedPayloadBytes,
              expectedBytes > 0,
              let rawPayloadLen = readUInt32BE(data, offset: 8 + headerLen) else {
            return nil
        }
        let payloadLen = Int(rawPayloadLen)
        guard payloadLen == expectedBytes,
              payloadLen <= maxPayloadBytes,
              data.count == 12 + headerLen + payloadLen else {
            return nil
        }
        let rgba = data.subdata(in: (12 + headerLen)..<data.count)
        return (header, rgba)
    }

    public static func encodeResponse(_ response: OCRWorkerResponsePayload) throws -> Data {
        let body = try JSONEncoder().encode(response)
        guard body.count <= maxResponseBytes else {
            throw NSError(domain: "iSnip.OCRWorker", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "OCR worker response exceeds size limit"
            ])
        }
        var out = Data()
        out.reserveCapacity(8 + body.count)
        appendUInt32BE(responseMagic, to: &out)
        appendUInt32BE(UInt32(body.count), to: &out)
        out.append(body)
        return out
    }

    public static func decodeResponse(from data: Data) -> OCRWorkerResponsePayload? {
        guard data.count >= 8,
              readUInt32BE(data, offset: 0) == responseMagic,
              let rawLen = readUInt32BE(data, offset: 4) else {
            return nil
        }
        let len = Int(rawLen)
        guard len > 0, len <= maxResponseBytes, data.count == 8 + len else { return nil }
        let body = data.subdata(in: 8..<data.count)
        return try? JSONDecoder().decode(OCRWorkerResponsePayload.self, from: body)
    }

    static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    public static func readUInt32BE(_ data: Data, offset: Int) -> UInt32? {
        guard offset >= 0, offset <= data.count - 4 else { return nil }
        let b0 = UInt32(data[data.startIndex + offset]) << 24
        let b1 = UInt32(data[data.startIndex + offset + 1]) << 16
        let b2 = UInt32(data[data.startIndex + offset + 2]) << 8
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return b0 | b1 | b2 | b3
    }
}

public enum OCRWorkerImageCodec {
    public static func extractRGBA(from image: CGImage) -> Data? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let (pixels, overflow1) = width.multipliedReportingOverflow(by: height)
        guard !overflow1 else { return nil }
        let (byteCount, overflow2) = pixels.multipliedReportingOverflow(by: 4)
        guard !overflow2, byteCount > 0, byteCount <= OCRWorkerFrameCodec.maxPayloadBytes else { return nil }

        var data = Data(count: byteCount)
        let ok = data.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? data : nil
    }

    public static func makeCGImage(rgba: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, overflow1) = width.multipliedReportingOverflow(by: height)
        guard !overflow1 else { return nil }
        let (expected, overflow2) = pixels.multipliedReportingOverflow(by: 4)
        guard !overflow2, expected > 0, expected <= OCRWorkerFrameCodec.maxPayloadBytes, rgba.count == expected else {
            return nil
        }
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

public enum OCRWorkerPipeIO {
    private static func remainingMilliseconds(until deadline: TimeInterval) -> Int32 {
        let deltaMs = ((deadline - ProcessInfo.processInfo.systemUptime) * 1000.0).rounded(.up)
        if !deltaMs.isFinite || deltaMs <= 0 { return 0 }
        return Int32(clamping: Int64(min(deltaMs, Double(Int32.max))))
    }

    public static func waitEvents(fd: Int32, events: Int16, timeoutMs: Int32) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0
        while true {
            let remainingMs = remainingMilliseconds(until: deadline)
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = poll(&pfd, 1, remainingMs)
            if rc > 0 {
                if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
                return (pfd.revents & events) != 0
            }
            if rc == 0 {
                return false
            }
            if errno == EINTR {
                if ProcessInfo.processInfo.systemUptime >= deadline { return false }
                continue
            }
            return false
        }
    }

    public static func waitReadable(fd: Int32, timeoutMs: Int32) -> Bool {
        waitEvents(fd: fd, events: Int16(POLLIN), timeoutMs: timeoutMs)
    }

    public static func readExact(fd: Int32, count: Int, timeoutMs: Int32) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buffer = Data(count: count)
        var received = 0
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0

        while received < count {
            let remainingMs = remainingMilliseconds(until: deadline)
            if remainingMs <= 0 { return nil }
            guard waitReadable(fd: fd, timeoutMs: remainingMs) else { return nil }
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: received), count - received)
            }
            if n > 0 {
                received += n
            } else if n == 0 {
                return nil // EOF
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buffer
    }

    /// Writes the full buffer with per-chunk `POLLOUT` timeout protection so a hung peer cannot block forever.
    public static func writeAll(fd: Int32, data: Data, timeoutMs: Int32 = 10_000) -> Bool {
        if data.isEmpty { return true }
        var written = 0
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while written < data.count {
                let remainingMs = remainingMilliseconds(until: deadline)
                if remainingMs <= 0 { return false }
                guard waitEvents(fd: fd, events: Int16(POLLOUT), timeoutMs: remainingMs) else { return false }
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    public static func writeRequestFrame(
        fd: Int32,
        header: OCRWorkerRequestHeader,
        rgbaData: Data,
        timeoutMs: Int32 = 15_000
    ) -> Bool {
        guard let prefix = try? OCRWorkerFrameCodec.encodeRequestPrefix(header: header, payloadByteCount: rgbaData.count) else {
            return false
        }
        guard writeAll(fd: fd, data: prefix, timeoutMs: min(5_000, timeoutMs)) else {
            return false
        }
        return writeAll(fd: fd, data: rgbaData, timeoutMs: timeoutMs)
    }

    public static func readRequestFrame(
        fd: Int32,
        idleTimeoutMs: Int32,
        bodyTimeoutMs: Int32 = 15_000
    ) -> (header: OCRWorkerRequestHeader, rgbaData: Data)? {
        guard waitReadable(fd: fd, timeoutMs: idleTimeoutMs),
              let prefix = readExact(fd: fd, count: 8, timeoutMs: bodyTimeoutMs),
              OCRWorkerFrameCodec.readUInt32BE(prefix, offset: 0) == OCRWorkerFrameCodec.requestMagic,
              let rawHeaderLen = OCRWorkerFrameCodec.readUInt32BE(prefix, offset: 4) else {
            return nil
        }
        let headerLen = Int(rawHeaderLen)
        guard headerLen > 0, headerLen <= OCRWorkerFrameCodec.maxHeaderBytes,
              let headerJSON = readExact(fd: fd, count: headerLen, timeoutMs: bodyTimeoutMs),
              let header = try? JSONDecoder().decode(OCRWorkerRequestHeader.self, from: headerJSON),
              let expectedBytes = header.expectedPayloadBytes,
              expectedBytes > 0,
              let payloadLenData = readExact(fd: fd, count: 4, timeoutMs: bodyTimeoutMs),
              let rawPayloadLen = OCRWorkerFrameCodec.readUInt32BE(payloadLenData, offset: 0) else {
            return nil
        }
        let payloadLen = Int(rawPayloadLen)
        guard payloadLen == expectedBytes,
              payloadLen <= OCRWorkerFrameCodec.maxPayloadBytes,
              let rgba = readExact(fd: fd, count: payloadLen, timeoutMs: bodyTimeoutMs) else {
            return nil
        }
        return (header, rgba)
    }

    public static func readResponseFrame(fd: Int32, timeoutMs: Int32) -> OCRWorkerResponsePayload? {
        guard let prefix = readExact(fd: fd, count: 8, timeoutMs: timeoutMs),
              OCRWorkerFrameCodec.readUInt32BE(prefix, offset: 0) == OCRWorkerFrameCodec.responseMagic,
              let rawBodyLen = OCRWorkerFrameCodec.readUInt32BE(prefix, offset: 4) else {
            return nil
        }
        let bodyLen = Int(rawBodyLen)
        guard bodyLen > 0, bodyLen <= OCRWorkerFrameCodec.maxResponseBytes,
              let body = readExact(fd: fd, count: bodyLen, timeoutMs: timeoutMs) else {
            return nil
        }
        return try? JSONDecoder().decode(OCRWorkerResponsePayload.self, from: body)
    }
}
